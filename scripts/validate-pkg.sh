#!/usr/bin/env bash
#
# validate-pkg.sh - Check the syntax, the keys and the strategy fields of a package YAML, and online
# that the requires rules can read the requirements of its current version
#
# Usage: ./scripts/validate-pkg.sh <package-name>
#        ./scripts/validate-pkg.sh --all [--online | <results>]
#        ./scripts/validate-pkg.sh --changed <list>
#        ./scripts/validate-pkg.sh --requirements <names> [<results> [--rules-later]]
#        ./scripts/validate-pkg.sh --rules <names> [<results>]
#        ./scripts/validate-pkg.sh --maintainers [<dir>]
#
# --all checks the syntax of every package alone, and with --online the requirements too. check-all.sh
# reads the error lines of each failed package from <results>.
# --changed checks the syntax of the packages that <list> names, as git diff -z prints them.
# --requirements checks the requirements of the packages that <names> names and times their requires
# rules, which --rules-later leaves to --rules, the jobs of a matrix in validate.yml.
# --maintainers checks the keys of <dir>, by default maintainers/ of the data directory.

set -euo pipefail
SCRIPT_DIR=${BASH_SOURCE[0]%/*}
[[ "$SCRIPT_DIR" != "${BASH_SOURCE[0]}" ]] || SCRIPT_DIR=.
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
require_cmd yq

# Every script in strategies/ is a strategy
VALID_STRATEGIES=()
for strategy_file in "${AURTOMATOR_DIR}"/strategies/*.sh; do
  [[ -f "$strategy_file" ]] || continue
  strategy_file="${strategy_file##*/}"
  VALID_STRATEGIES+=("${strategy_file%.sh}")
done
readonly VALID_STRATEGIES

# The top-level keys that the scripts read
readonly PACKAGE_KEYS="name strategy current last_updated current_asset current_source accept_moved pkgver_dash pkgver_format allow_downgrade allow_version_jump allow_missing_arch arch_wait arch_out cooldown_days alerts upstream python ruby"

# The upstream keys that each strategy reads, in the order of the strategy
# table of README.md. One test compares them with the keys the scripts name.
readonly UPSTREAM_KEYS=(
  "github-release: project tag_version_regex tag_version_replace asset_regex asset_var max_answer_mb"
  "github-tag: project tag_version_regex tag_version_replace asset_regex asset_var max_answer_mb"
  "github-nightly: project nightly_tag nightly_tag_regex channel version_source version_pattern date_format tag_version_regex tag_version_replace max_answer_mb"
  "github-asset: project tag assets max_answer_mb"
  "gitlab-tag: host project tag_version_regex tag_version_replace max_answer_mb"
  "gitea-tag: host project tag_version_regex tag_version_replace max_answer_mb"
  "gitea-release: host project tag_version_regex tag_version_replace max_answer_mb"
  "git-tag: url tag_version_regex tag_version_replace max_answer_mb"
  "git-latest: type url host project branch describe tag_prefix"
  "pypi: registry pin_from max_answer_mb"
  "npm: registry max_answer_mb"
  "crates: registry prerelease max_answer_mb"
  "rubygems: registry max_answer_mb"
  "repology: repology max_answer_mb"
  "archpkg: archpkg testing max_answer_mb"
  "webpage-scrape: url pattern user_agent max_answer_mb"
  "kde-tarball: project path max_answer_mb"
)

# Succeeds when $1 is one of the words of $2, split by spaces; a substring match would pass a
# key such as "name strategy"
in_words() {
  local words word
  read -ra words <<<"$2"
  for word in "${words[@]}"; do
    [[ "$word" != "$1" ]] || return 0
  done
  return 1
}

# The keys of package file KEYS_FILE, and those of its upstream map after upstream., which
# validate_pkg reads
KEYS_FILE=""
declare -A FILE_KEYS=()

# The scans of validate_pkg and the patterns they read; bash hands a command no readonly variable
# set in front of it, so the patterns stay writable
readonly DUP_EXPR='[.. | select(tag == "!!map") | select((keys | length) != (keys | unique | length))] | length'
readonly CONTROL_EXPR='[... | select(kind == "scalar") | (. tag = "!!str") | select(test(strenv(CONTROL_RE)))] | length'
readonly ASCII_EXPR='[... | select(kind == "scalar") | (. tag = "!!str")
    | select(path | join(".") | test(strenv(NOTE_PATH)) | not) | select(test(strenv(ASCII_RE)))] | length'
readonly HIDDEN_EXPR='[... | select(kind == "scalar") | (. tag = "!!str")
    | select(path | join(".") | test(strenv(NOTE_PATH))) | select(test(strenv(HIDDEN_RE)))] | length'
CONTROL_RE='[\x00-\x08\x0a-\x1f\x7f\x{80}-\x{9f}]' NOTE_PATH='^alerts[.][0-9]+[.]note$' ASCII_RE='[^\t -~]'
# Hangul fillers, blank Khmer vowels, the blank Braille pattern and variation selectors show nothing, and
# the emoji form takes a symbol before it; combining marks after a space or at the start stand alone
HIDDEN_RE='[\p{Cf}\p{Zl}\p{Zp}\x{115F}\x{1160}\x{3164}\x{FFA0}\x{2800}\x{1D159}\x{034F}\x{17B4}\x{17B5}\x{180B}-\x{180D}\x{180F}\x{FE00}-\x{FE0E}\x{E0100}-\x{E01EF}]|[^ \P{Zs}]|(^|[^\p{So}])\x{FE0F}|(^|\s)\p{M}'

# Lines for each key of the document, upstream, current_source and accept_moved with the tag, text and
# text after // "" of its value, then a line of tags and counts; the scans set each scalar tag to !!str
readonly FIELDS_EXPR='(if tag == "!!map" then (to_entries | map(["k"] + .)) +
  (if (.upstream | tag) == "!!map" then .upstream | to_entries | map(["u"] + .) else [] end) +
  (if (.current_source | tag) == "!!map" then .current_source | to_entries | map(["c"] + .) else [] end) +
  (if (.accept_moved | tag) == "!!map" then .accept_moved | to_entries | map(["a"] + .) else [] end) else [] end)[] |
  [.[0], (.[1].key | tostring), (.[1].value | tag), (.[1].value | tostring), ((.[1].value // "") | tostring)] |
  .[0:(if (.[3] + .[4]) | test("\n") then 3 else 5 end)] | map("x" + tostring) | join(strenv(SEP)),
  (["h", document_index, tag, (if tag == "!!map" then (.upstream | tag) else "" end),
  (if tag == "!!map" then [(., .upstream, .current_source, .accept_moved) | select(tag == "!!map") | keys[] |
  select(kind != "scalar")] | length else 0 end),
  ('"$DUP_EXPR"'), ('"$CONTROL_EXPR"'), ('"$ASCII_EXPR"'), ('"$HIDDEN_EXPR"')] |
  map("x" + tostring) | join(strenv(SEP)))'

# What read_fields read: the tags and counts of file FIELDS_FILE, and for file VALUES_FILE the keys
# of the document as top and of those three maps, and the values as <map>.<key>
FIELDS_FILE="" VALUES_FILE=""
FIELDS=()
declare -A FILE_VALUES=() FILE_MAP_KEYS=()

# Run yq expression $2 on file $1 with the patterns of the scans
scan_yq() {
  SEP=$'\x1f' CONTROL_RE=$CONTROL_RE NOTE_PATH=$NOTE_PATH ASCII_RE=$ASCII_RE HIDDEN_RE=$HIDDEN_RE yq -N -r "$2" "$1"
}

# Set REPLY to item $1 of FIELDS of file $2, or to what yq expression $3 prints for the file
scan_count() {
  if [[ "$2" == "$FIELDS_FILE" ]]; then
    REPLY=${FIELDS[$1]}
  else
    REPLY=$(scan_yq "$2" "$3")
  fi
}

# pkg_get of lib.sh, which prints what yq prints with no yq for the keys and values that read_fields
# read of VALUES_FILE and for a key that KEYS_FILE lacks
pkg_get() {
  local re='^(explode\(\.\) \| )?\.((upstream\.)?[a-z_]+)( \| tag| // "")?$' entry name
  local values_re='^(explode\(\.\) \| )?\.((upstream\.|current_source\.|accept_moved\.)?[a-z_]+)( \| tag| // "")?$'
  local maps='(upstream|current_source|accept_moved)'
  local keys_re='^(\.'"$maps"'( // \{\})? \| )?keys \| \.\[\]$' has_re='^\.'"$maps"' \| has\("([a-z_]+)"\)$'
  if [[ "$1" == "$VALUES_FILE" && "$2" =~ $keys_re ]]; then
    name=${BASH_REMATCH[2]:-top}
    # .upstream // {} of no upstream or a null one has no keys
    if [[ -v "FILE_MAP_KEYS[$name]" ]] || [[ -n "${BASH_REMATCH[3]}" && "${FILE_VALUES[$name]-!!null}" == '!!null'* ]]; then
      printf '%s' "${FILE_MAP_KEYS[$name]-}"
      return 0
    fi
  elif [[ "$1" == "$VALUES_FILE" && "$2" =~ $has_re && -v "FILE_MAP_KEYS[${BASH_REMATCH[1]}]" ]]; then
    name=${BASH_REMATCH[2]}
    if [[ $'\n'"${FILE_MAP_KEYS[${BASH_REMATCH[1]}]}" == *$'\n'"$name"$'\n'* ]]; then
      echo true
    else
      echo false
    fi
    return 0
  fi
  if [[ "$2" =~ $values_re && "$1" == "$VALUES_FILE" && -v "FILE_VALUES[${BASH_REMATCH[2]}]" ]]; then
    entry=${FILE_VALUES[${BASH_REMATCH[2]}]}
    if [[ "${BASH_REMATCH[4]}" == " | tag" ]]; then
      printf '%s\n' "${entry%%$'\x1f'*}"
      return 0
    elif [[ "$entry" == *$'\x1f'* ]]; then
      entry=${entry#*$'\x1f'}
      if [[ "${BASH_REMATCH[4]}" == ' // ""' ]]; then
        printf '%s\n' "${entry#*$'\x1f'}"
      else
        printf '%s\n' "${entry%$'\x1f'*}"
      fi
      return 0
    fi
  fi
  if [[ "$1" == "$KEYS_FILE" && "$2" =~ $re ]]; then
    if [[ ! -v "FILE_KEYS[${BASH_REMATCH[2]}]" ]]; then
      case "${BASH_REMATCH[4]}" in
        " | tag") echo '!!null' ;;
        ' // ""') echo ;;
        *) echo null ;;
      esac
      return 0
    fi
  fi
  yq -r "$2" "$1"
}

# Set FIELDS of package file $1, and the keys and values of a file without anchors, aliases, tags or
# merge keys whose keys are scalars, from one yq call; fails when yq fails
read_fields() {
  local file=$1 out line key map sep=$'\x1f' text=""
  local -a parts
  FIELDS_FILE="" VALUES_FILE="" FIELDS=() FILE_VALUES=() FILE_MAP_KEYS=()
  out=$(scan_yq "$file" "$FIELDS_EXPR" 2>/dev/null) || return 1
  # The line of tags and counts ends the output, and no key or value prints after it
  IFS=$sep read -r -a parts <<<"${out##*$'\n'}"
  ((${#parts[@]} == 9)) && [[ "${parts[0]}" == xh ]] || return 1
  parts=("${parts[@]#x}")
  # Files of more than one document are no map of fields, as for yq
  [[ "${parts[1]}" == 0 ]] || parts[2]=""
  FIELDS=("${parts[@]:2}")
  FIELDS_FILE=$file
  # Keys and values hold no line break or separator once the scan finds no control character
  IFS= read -r -d '' text <"$file" || true
  [[ "${FIELDS[0]}" == '!!map' && "${FIELDS[2]}" == 0 && "${FIELDS[4]}" == 0 && "$out" == *$'\n'* ]] || return 0
  [[ "$text" != *[\*\&\!]* && "$text" != *"<<"* ]] || return 0
  FILE_MAP_KEYS[top]=""
  while IFS= read -r line; do
    IFS=$sep read -r -a parts <<<"$line"
    # Bash arrays take no empty key
    if ((${#parts[@]} != 3 && ${#parts[@]} != 5)) || [[ "${parts[0]}" != x[kuca] || "${parts[1]}" == x ]]; then
      FILE_VALUES=() FILE_MAP_KEYS=()
      return 0
    fi
    parts=("${parts[@]#x}")
    case ${parts[0]} in
      k) map=top ;;
      u) map=upstream ;;
      c) map=current_source ;;
      *) map=accept_moved ;;
    esac
    key=${parts[1]}
    FILE_MAP_KEYS[$map]+=$key$'\n'
    if [[ "$map" != top ]]; then
      key=$map.$key
    elif [[ "$key" == *.* ]]; then
      # The values of the maps take the names <map>.<key>
      continue
    fi
    FILE_VALUES[$key]=${parts[2]}
    ((${#parts[@]} == 3)) || FILE_VALUES[$key]+="$sep${parts[3]}$sep${parts[4]}"
  done <<<"${out%$'\n'*}"
  # Maps without keys list none
  for map in upstream current_source accept_moved; do
    [[ "${FILE_VALUES[$map]-}" != '!!map' && "${FILE_VALUES[$map]-}" != '!!map'$sep* ]] || FILE_MAP_KEYS[$map]+=""
  done
  VALUES_FILE=$file
}

# Succeeds when field $2 of package file $1 is missing or a boolean that pkg_bool reads
flag_ok() {
  pkg_bool "$1" "$2" >/dev/null 2>&1
}

# Print the upstream keys of strategy $1, or fail when UPSTREAM_KEYS has no line for it
upstream_keys() {
  local line
  for line in "${UPSTREAM_KEYS[@]}"; do
    if [[ "${line%%:*}" == "$1" ]]; then
      printf '%s\n' "${line#*: }"
      return 0
    fi
  done
  return 1
}

# Print list $1 of names joined by ", " with each name in single quotes
quote_list() {
  local sep="', '"
  printf "'%s'\n" "${1//, /$sep}"
}

# Print the strategies that read upstream key $1, as "the 'git-latest' strategy" or "the
# 'github-release' and 'github-tag' strategies", or fail when no strategy reads it
key_strategies() {
  local line names=() list i
  for line in "${UPSTREAM_KEYS[@]}"; do
    ! in_words "$1" "${line#*: }" || names+=("${line%%:*}")
  done
  case ${#names[@]} in
    0) return 1 ;;
    1) printf "the '%s' strategy\n" "${names[0]}" ;;
    *)
      list="'${names[0]}'"
      for ((i = 1; i < ${#names[@]} - 1; i++)); do
        list+=", '${names[i]}'"
      done
      printf "the %s and '%s' strategies\n" "$list" "${names[-1]}"
      ;;
  esac
}

# Prints packages/ and the name of package file $1, quoted outside the pattern of package names, since
# a pull request can name a file with a line break and a workflow command
shown_file() {
  local LC_ALL=C name="${1##*/}"
  [[ "$name" =~ ^[a-z0-9][a-z0-9.+_-]*\.yml$ ]] || name=${name@Q}
  printf 'packages/%s\n' "$name"
}

# Check the python key of package file $1 of strategy $2: none, or a map of the source keys pypi,
# release and pyproject, map, from PyPI names to package names, and skip, paths that imports leaves out
validate_python() {
  local file="$1" shown errors=0 key value unknown path pypi pyproject tag text entry
  local -a entries
  shown=$(shown_file "$file")
  tag=$(pkg_get "$file" '.python | tag') || return 1
  case $tag in
    "!!null") return 0 ;;
    "!!map") ;;
    *)
      value=$(pkg_get "$file" '.python | select(tag == "!!str")') || return 1
      [[ "$value" != none ]] || return 0
      log_err "$shown: 'python' must be 'none' or a map"
      return 1
      ;;
  esac
  pypi=$(pkg_get "$file" '.python.pypi // ""')
  pyproject=$(pkg_get "$file" '.python.pyproject // ""')
  if [[ -n "$pypi" ]] && ! pypi_name "$pypi" >/dev/null; then
    log_err "$shown: 'python.pypi' must be a PyPI project name of A-Za-z0-9._- that starts and ends with a letter or digit: ${pypi@Q}"
    errors=1
  fi
  value=$(pkg_get "$file" '.python.release // ""')
  if [[ -n "$value" && "$value" != newest ]]; then
    log_err "$shown: 'python.release' must be 'newest': ${value@Q}"
    errors=1
  elif [[ -n "$value" && -z "$pypi" ]]; then
    log_err "$shown: 'python.release' applies with 'python.pypi' alone"
    errors=1
  fi
  if [[ -n "$pyproject" ]] && { ! [[ "$pyproject" =~ ^[A-Za-z0-9._/-]+\.toml$ ]] ||
    [[ "$pyproject" == /* || "/$pyproject/" == */../* ]]; }; then
    log_err "$shown: 'python.pyproject' must be a relative path to a .toml file without ..: ${pyproject@Q}"
    errors=1
  fi
  if [[ -n "$pypi" && -n "$pyproject" ]]; then
    log_err "$shown: 'python.pypi' and 'python.pyproject' exclude each other"
    errors=1
  fi
  if [[ "$2" == pypi && -n "$pypi$pyproject$value" ]]; then
    log_err "$shown: 'python.pypi', 'python.release' and 'python.pyproject' do not apply to the 'pypi' strategy, which reads 'upstream.registry'"
    errors=1
  fi
  unknown=$(pkg_get "$file" '.python | [keys[] | select(. != "map" and . != "skip" and . != "pypi" and . != "release" and . != "pyproject")] | join(", ")')
  if [[ -n "$unknown" ]]; then
    log_err "$shown: 'python': unknown key: $(quote_list "$unknown")"
    errors=1
  fi
  tag=$(pkg_get "$file" '.python.map | tag') || return 1
  case $tag in
    "!!null") ;;
    "!!map")
      text=$(pkg_get "$file" '.python.map | to_entries[] | [.key, ((.value | select(tag == "!!str")) // (.value | to_json(0)))] | join("\t")') || return 1
      text_lines entries "$text"
      for entry in "${entries[@]}"; do
        IFS=$'\t' read -r key value <<<"$entry"
        if ! pypi_name "$key" >/dev/null; then
          log_err "$shown: 'python.map': ${key@Q} is not a PyPI name"
          errors=1
        elif ! [[ "$value" =~ ^[a-z0-9@_+][a-z0-9@._+-]*$ ]]; then
          log_err "$shown: 'python.map.$key' must be a package name of a-z, 0-9 and @ . _ + -: ${value@Q}"
          errors=1
        fi
      done
      ;;
    *)
      log_err "$shown: 'python.map' must be a map of PyPI names to package names"
      errors=1
      ;;
  esac
  tag=$(pkg_get "$file" '.python.skip | tag') || return 1
  case $tag in
    "!!null") ;;
    "!!seq")
      output_lines entries pkg_get "$file" '.python.skip[] | (select(tag == "!!str") // to_json(0))' || return 1
      for path in "${entries[@]}"; do
        if [[ -z "$path" || "$path" == /* || "/$path/" == */../* ]]; then
          log_err "$shown: 'python.skip': ${path@Q} must be a relative path without .."
          errors=1
        fi
      done
      ;;
    *)
      log_err "$shown: 'python.skip' must be a list of relative paths"
      errors=1
      ;;
  esac
  return "$errors"
}

# Check the ruby key of package file $1 of strategy $2: none, or a map of gem, the source of the
# requirements, map, skip and relax, true when the PKGBUILD turns ~> into >=
validate_ruby() {
  local file="$1" shown errors=0 key value unknown tag text entry
  local -a entries
  shown=$(shown_file "$file")
  tag=$(pkg_get "$file" '.ruby | tag') || return 1
  case $tag in
    "!!null") return 0 ;;
    "!!map") ;;
    *)
      value=$(pkg_get "$file" '.ruby | select(tag == "!!str")') || return 1
      [[ "$value" != none ]] || return 0
      log_err "$shown: 'ruby' must be 'none' or a map"
      return 1
      ;;
  esac
  value=$(pkg_get "$file" '.ruby.gem // ""')
  if [[ -n "$value" ]] && ! [[ "$value" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
    log_err "$shown: 'ruby.gem' must be a gem name of A-Za-z0-9._- that starts with a letter or digit: ${value@Q}"
    errors=1
  elif [[ -n "$value" && "$2" == rubygems ]]; then
    log_err "$shown: 'ruby.gem' does not apply to the 'rubygems' strategy, which reads 'upstream.registry'"
    errors=1
  fi
  unknown=$(pkg_get "$file" '.ruby | [keys[] | select(. != "gem" and . != "map" and . != "skip" and . != "relax")] | join(", ")')
  if [[ -n "$unknown" ]]; then
    log_err "$shown: 'ruby': unknown key: $(quote_list "$unknown")"
    errors=1
  fi
  tag=$(pkg_get "$file" '.ruby.map | tag') || return 1
  case $tag in
    "!!null") ;;
    "!!map")
      text=$(pkg_get "$file" '.ruby.map | to_entries[] | [.key, ((.value | select(tag == "!!str")) // (.value | to_json(0)))] | join("\t")') || return 1
      text_lines entries "$text"
      for entry in "${entries[@]}"; do
        IFS=$'\t' read -r key value <<<"$entry"
        if ! [[ "$key" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
          log_err "$shown: 'ruby.map': ${key@Q} is not a gem name"
          errors=1
        elif ! [[ "$value" =~ ^[a-z0-9@_+][a-z0-9@._+-]*$ ]]; then
          log_err "$shown: 'ruby.map.$key' must be a package name of a-z, 0-9 and @ . _ + -: ${value@Q}"
          errors=1
        fi
      done
      ;;
    *)
      log_err "$shown: 'ruby.map' must be a map of gem names to package names"
      errors=1
      ;;
  esac
  tag=$(pkg_get "$file" '.ruby.skip | tag') || return 1
  case $tag in
    "!!null") ;;
    "!!seq")
      output_lines entries pkg_get "$file" '.ruby.skip[] | (select(tag == "!!str") // to_json(0))' || return 1
      for value in "${entries[@]}"; do
        if ! [[ "$value" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
          log_err "$shown: 'ruby.skip': ${value@Q} is not a gem name"
          errors=1
        fi
      done
      ;;
    *)
      log_err "$shown: 'ruby.skip' must be a list of gem names"
      errors=1
      ;;
  esac
  if ! flag_ok "$file" .ruby.relax; then
    log_err "$shown: 'ruby.relax' must be 'true' or 'false'"
    errors=1
  fi
  return "$errors"
}

# Check entry $2 of the alerts of package file $1, with pkgver_format $3 if any, strategy $4
# and pkgver_dash set when $5 is true; the errors go to stderr
validate_alert() {
  local file="$1" i="$2" format="$3" shown key="alerts[$2]" errors=0 unknown tag value requires count source has
  shown=$(shown_file "$file")
  tag=$(pkg_get "$file" ".alerts[$i] | tag") || return 1
  if [[ "$tag" != "!!map" ]]; then
    log_err "$shown: '$key' must be a map with 'note' and one of 'when', 'from', 'match', 'requires'"
    return 1
  fi
  unknown=$(pkg_get "$file" ".alerts[$i] | [keys[] | select(. != \"when\" and . != \"from\" and . != \"match\" and . != \"requires\" and . != \"note\" and . != \"hold\")] | join(\", \")")
  if [[ -n "$unknown" ]]; then
    log_err "$shown: '$key': unknown key: $(quote_list "$unknown")"
    errors=1
  fi
  count=$(pkg_get "$file" ".alerts[$i] | [keys[] | select(. == \"when\" or . == \"from\" or . == \"match\" or . == \"requires\")] | length") || return 1
  if [[ "$count" != 1 ]]; then
    log_err "$shown: '$key' must hold exactly one of 'when', 'from', 'match', 'requires'"
    errors=1
  fi

  # changed compares the releases of current and the new version on PyPI, so current takes
  # the spelling of PyPI, which pkgver_format and pkgver_dash change
  tag=$(pkg_get "$file" ".alerts[$i].requires | tag")
  value=$(pkg_get "$file" ".alerts[$i].requires")
  requires=$value source="" has=""
  if [[ "$tag" != "!!null" ]]; then
    source=$(pkg_get "$file" '(.python | select(tag == "!!map") | .pypi // .pyproject) // (.ruby | select(tag == "!!map") | .gem) // ""') || return 1
    has=$(pkg_get "$file" '.python | select(tag == "!!map") | .release // .pyproject // ""') || return 1
  fi
  if [[ "$tag" != "!!null" && "$value" != changed && "$value" != unmet && "$value" != imports ]]; then
    log_err "$shown: '$key.requires' must be 'changed', 'unmet' or 'imports', got ${value@Q}"
    errors=1
  elif [[ "$tag" != "!!null" && "$4" != pypi && "$4" != rubygems && -z "$source" ]]; then
    log_err "$shown: '$key': 'requires' needs strategy 'pypi' or 'rubygems', 'python.pypi', 'python.pyproject' or 'ruby.gem'"
    errors=1
  elif [[ "$value" == changed && -n "$has" ]]; then
    log_err "$shown: '$key': 'requires: changed' does not apply with 'python.release' or 'python.pyproject'"
    errors=1
  elif [[ "$value" == changed && -n "$format" ]]; then
    log_err "$shown: '$key': 'requires: changed' does not apply with 'pkgver_format'"
    errors=1
  elif [[ "$value" == changed && "$5" == true ]]; then
    log_err "$shown: '$key': 'requires: changed' does not apply with 'pkgver_dash'"
    errors=1
  fi

  tag=$(pkg_get "$file" ".alerts[$i].when | tag")
  value=$(pkg_get "$file" ".alerts[$i].when")
  if [[ "$tag" != "!!null" && "$value" != major ]]; then
    log_err "$shown: '$key.when' must be 'major', got ${value@Q}"
    errors=1
  # The fixed text of a format such as 4.%s holds the first number
  elif [[ "$tag" != "!!null" && -n "$format" ]]; then
    log_err "$shown: '$key': 'when: major' does not apply with 'pkgver_format'"
    errors=1
  fi

  tag=$(pkg_get "$file" ".alerts[$i].from | tag")
  value=$(pkg_get "$file" ".alerts[$i].from")
  if [[ "$tag" != "!!null" ]] && ! validate_pkgver "$value" 2>/dev/null; then
    log_err "$shown: '$key.from' must be a version of at most 64 characters of A-Za-z0-9 . _ + with a digit: ${value@Q}"
    errors=1
  fi

  tag=$(pkg_get "$file" ".alerts[$i].match | tag")
  value=$(pkg_get "$file" ".alerts[$i].match")
  if [[ "$tag" != "!!null" ]] && { [[ "$tag" != "!!str" || -z "$value" ]] || ! ere_valid "$value"; }; then
    log_err "$shown: '$key.match' must be a non-empty ERE that bash accepts: ${value@Q}"
    errors=1
  fi

  # requires rules note the change of the requirements, and a note of their own is optional
  has=$(pkg_get "$file" ".alerts[$i] | (has(\"note\") or (has(\"requires\") | not))") || return 1
  if [[ "$has" == true ]] && ! alert_note "$file" "$i" >/dev/null; then
    log_err "$shown: '$key.note' $(alert_note_error "$file" "$i")"
    errors=1
  fi

  if ! flag_ok "$file" ".alerts[$i].hold"; then
    log_err "$shown: '$key.hold' must be 'true' or 'false'"
    errors=1
  elif [[ "$requires" == imports ]] && value=$(pkg_bool "$file" ".alerts[$i].hold" 2>/dev/null) && [[ "$value" == true ]]; then
    log_err "$shown: '$key.hold' does not apply to 'requires: imports'"
    errors=1
  fi

  return "$errors"
}

# Check one package YAML file; the errors go to stderr
validate_pkg() {
  # Bash bracket ranges take more than ASCII under UTF-8 locales other than C.UTF-8
  local -x LC_ALL=C
  local file="$1"
  local errors=0
  # The messages name the file in the data directory, as the user sees it
  local shown
  shown=$(shown_file "$file")
  KEYS_FILE=""
  FILE_KEYS=()

  # --- YAML syntax ---
  # For a file read_fields cannot read, yq reads stdin: its first error line names no file, and holds the line and the reason
  local error line head
  if ! read_fields "$file" && ! error=$(yq '.' 2>&1 >/dev/null <"$file"); then
    error=${error%%$'\n'*}
    error=${error#"Error: bad file '-': "}
    # yq reads a tab of an indent as a character that cannot start any token
    if [[ "$error" =~ \ at\ L([0-9]{1,9})\.C([0-9]{1,9}):\ found\ character\ that\ cannot\ start\ any\ token$ ]]; then
      line=${BASH_REMATCH[1]}
      head=$(sed -n "${line}{p;q}" "$file")
      head=${head:0:${BASH_REMATCH[2]}}
      if [[ "$head" == *$'\t' && -z "${head//[[:blank:]]/}" ]]; then
        log_err "Invalid YAML syntax: $shown: line $line indents with a tab, and YAML indents with spaces"
        return 1
      fi
    fi
    log_err "Invalid YAML syntax: $shown${error:+: ${error//[[:cntrl:]]/?}}"
    return 1
  fi
  scan_count 0 "$file" tag
  if [[ "$REPLY" != "!!map" ]]; then
    log_err "$shown must be a map of fields"
    return 1
  fi
  # yq ends a line at these characters and a diff does not, so a review can read a key
  # as part of a comment; a CR before a newline ends a line for both
  if grep -q -e $'\r.' -e $'\xc2\x85' -e $'\xe2\x80\xa8' -e $'\xe2\x80\xa9' "$file"; then
    log_err "$shown holds a carriage return inside a line, a NEL, a U+2028 or a U+2029, which 'yq' reads as a line break"
    return 1
  fi
  # yq reads the last of two equal keys, and a review reads the first
  scan_count 3 "$file" "$DUP_EXPR"
  if [[ "$REPLY" != 0 ]]; then
    log_err "$shown holds a key twice in one mapping"
    return 1
  fi
  # The messages print keys and values, and a terminal takes a control character as a
  # command; yq -r prints the text of a scalar of any tag, so the check reads them as text
  scan_count 4 "$file" "$CONTROL_EXPR"
  if [[ "$REPLY" != 0 ]]; then
    log_err "$shown: a key or a value holds a control character"
    return 1
  fi
  # Diffs show no zero-width or bidi character, so values outside the notes for people are printable
  # ASCII or tabs, and notes hold no format character, blank letter, lone mark or space but U+0020
  scan_count 5 "$file" "$ASCII_EXPR"
  if [[ "$REPLY" != 0 ]]; then
    log_err "$shown: a key or a value outside 'alerts[].note' holds a character other than printable ASCII and tab"
    return 1
  fi
  scan_count 6 "$file" "$HIDDEN_EXPR"
  if [[ "$REPLY" != 0 ]]; then
    log_err "$shown: 'alerts[].note' holds a format character, a blank letter or mark, or a space other than U+0020"
    return 1
  fi

  # yq prints null as nothing here, and the string "null" as a value
  local name strategy
  name=$(pkg_get "$file" '.name // ""')
  strategy=$(pkg_get "$file" '.strategy // ""')

  # --- Required core fields ---
  # check-all.sh finds a package by its name, never by its file
  local stem="${file##*/}"
  stem="${stem%.yml}"
  if [[ -z "$name" ]]; then
    log_err "$shown: missing required field 'name'"
    ((errors++))
  elif [[ ! "$name" =~ ^[a-z0-9][a-z0-9.+_-]*$ ]]; then
    log_err "$shown: name ${name@Q} must start with a-z or 0-9 and hold only a-z, 0-9 and . _ + -"
    ((errors++))
  elif [[ "$name" != "$stem" ]]; then
    log_err "$shown: name ${name@Q} must equal the file name ${stem@Q}"
    ((errors++))
  fi

  if [[ -z "$strategy" ]]; then
    log_err "$shown: missing required field 'strategy'"
    ((errors++))
    # Strategy-specific fields cannot be checked without a strategy
    return 1
  fi

  # --- Valid strategy name ---
  local valid=false
  for s in "${VALID_STRATEGIES[@]}"; do
    if [[ "$strategy" == "$s" ]]; then
      valid=true
      break
    fi
  done
  if [[ "$valid" == "false" ]]; then
    log_err "$shown: unknown strategy '$strategy' (valid: ${VALID_STRATEGIES[*]})"
    ((errors++))
    return 1
  fi

  # --- Keys that no script reads ---

  local keys key unknown=() list strategy_keys where text="" tag
  output_lines keys pkg_get "$file" 'keys | .[]' || return 1
  for key in "${keys[@]}"; do
    # Bash refuses an empty subscript, and the key "" stays unknown
    [[ -z "$key" ]] || FILE_KEYS["$key"]=1
    in_words "$key" "$PACKAGE_KEYS" || unknown+=("$key")
  done
  if ((${#unknown[@]} > 0)); then
    printf -v list "'%s', " "${unknown[@]}"
    log_err "$shown: unknown key: ${list%, }"
    ((errors++))
  fi

  tag=$(pkg_get "$file" '.upstream | tag') || return 1
  if [[ "$tag" =~ ^!!(null|map)$ ]]; then
    output_lines keys pkg_get "$file" '.upstream // {} | keys | .[]' || return 1
  else
    log_err "$shown: 'upstream' must be a map"
    return 1
  fi
  for key in "${keys[@]}"; do
    FILE_KEYS["upstream.$key"]=1
  done
  # Anchors, aliases, merge keys and tags can bring keys that keys does not list
  IFS= read -r -d '' text <"$file" || true
  [[ "$text" == *[\*\&\!]* || "$text" == *"<<"* ]] || KEYS_FILE=$file
  if ((${#keys[@]} > 0)) && ! strategy_keys=$(upstream_keys "$strategy"); then
    log_err "$shown: 'validate-pkg.sh' lists no 'upstream' keys for the strategy '$strategy'"
    ((errors++))
  elif ((${#keys[@]} > 0)); then
    for key in "${keys[@]}"; do
      ! in_words "$key" "$strategy_keys" || continue
      if where=$(key_strategies "$key"); then
        log_err "$shown: 'upstream.$key' applies to $where only"
      else
        log_err "$shown: 'upstream.$key' is not a field of any strategy"
      fi
      ((errors++))
    done
  fi

  # --- Optional fields ---

  local flag
  for flag in allow_downgrade allow_version_jump allow_missing_arch; do
    if ! flag_ok "$file" ".$flag"; then
      log_err "$shown: '$flag' must be 'true' or 'false'"
      ((errors++))
    fi
  done

  local answer_tag answer_mb
  answer_tag=$(pkg_get "$file" '.upstream.max_answer_mb | tag')
  if [[ "$answer_tag" != "!!null" ]]; then
    answer_mb=$(pkg_get "$file" '.upstream.max_answer_mb')
    if [[ "$answer_tag" != "!!int" || ! "$answer_mb" =~ ^[1-9][0-9]{0,2}$ ]] || ((answer_mb > 500)); then
      log_err "$shown: 'upstream.max_answer_mb' must be a whole number from 1 to 500"
      ((errors++))
    fi
  fi

  local cooldown_tag cooldown_days
  cooldown_tag=$(pkg_get "$file" '.cooldown_days | tag')
  if [[ "$cooldown_tag" != "!!null" ]]; then
    cooldown_days=$(pkg_get "$file" '.cooldown_days')
    if [[ "$cooldown_tag" != "!!int" || ! "$cooldown_days" =~ ^(0|[1-9][0-9]{0,2})$ ]] || ((cooldown_days > 365)); then
      log_err "$shown: 'cooldown_days' must be a whole number from 0 to 365"
      ((errors++))
    fi
  fi

  # '' drops the dash, so pkgver_dash counts as set when it is empty
  local pkgver_dash="" dash_set=false
  tag=$(pkg_get "$file" '.pkgver_dash | tag') || return 1
  if [[ "$tag" != "!!null" ]]; then
    dash_set=true
    pkgver_dash=$(pkg_get "$file" '.pkgver_dash')
    if [[ "$pkgver_dash" != "_" && "$pkgver_dash" != "." && -n "$pkgver_dash" ]]; then
      log_err "$shown: 'pkgver_dash' must be '_', '.' or ''"
      ((errors++))
    fi
  fi

  local current_value
  current_value=$(pkg_get "$file" '.current // ""')
  if [[ -n "$current_value" ]] && ! validate_pkgver "$current_value" 2>/dev/null; then
    log_err "$shown: 'current' must hold a digit and at most 64 characters of A-Za-z0-9 . _ +: ${current_value@Q}"
    ((errors++))
  fi

  # Future dates hold the cooldown of the package until they pass
  local last_updated today now
  last_updated=$(pkg_get "$file" '.last_updated // ""')
  today=$(date -u +%F) || return 1
  if [[ -n "$last_updated" ]] && ! valid_date "$last_updated"; then
    log_err "$shown: 'last_updated' must be a date YYYY-MM-DD: ${last_updated@Q}"
    ((errors++))
  elif [[ "$last_updated" > "$today" ]]; then
    log_err "$shown: 'last_updated' is later than today: $last_updated"
    ((errors++))
  fi

  local out_tag arch commit
  out_tag=$(pkg_get "$file" '.arch_out | tag')
  if [[ "$out_tag" == "!!map" ]]; then
    output_lines keys pkg_get "$file" '.arch_out | keys | .[]' || return 1
    for arch in "${keys[@]}"; do
      commit=$(ARCH="$arch" yq -r '.arch_out[strenv(ARCH)]' "$file")
      if [[ ! "$arch" =~ ^[a-z0-9_]+$ ]]; then
        log_err "$shown: 'arch_out': an arch name may hold a-z0-9_ only: ${arch@Q}"
        ((errors++))
      elif [[ ! "$commit" =~ ^[0-9a-f]{40}$ ]]; then
        log_err "$shown: 'arch_out.$arch' must be a commit id of 40 hex digits: ${commit@Q}"
        ((errors++))
      fi
    done
  elif [[ "$out_tag" != "!!null" ]]; then
    log_err "$shown: 'arch_out' must be a map of arch names to commit ids"
    ((errors++))
  fi

  local wait_tag wait_keys wait_version since wait_commit wait_arches
  wait_tag=$(pkg_get "$file" '.arch_wait | tag')
  [[ "$wait_tag" != "!!map" ]] || wait_keys=$(pkg_get "$file" '.arch_wait | keys | sort | join(" ")')
  if [[ "$wait_tag" != "!!null" ]]; then
    if [[ "$wait_tag" != "!!map" || ("$wait_keys" != "since version" && "$wait_keys" != "arches commit since version") ]]; then
      log_err "$shown: 'arch_wait' must be a map with 'version' and 'since', or 'version', 'since', 'commit' and 'arches', and no other key"
      ((errors++))
    else
      if [[ "$wait_keys" == "arches commit since version" ]]; then
        wait_commit=$(pkg_get "$file" '.arch_wait.commit')
        wait_arches=$(pkg_get "$file" '.arch_wait.arches')
        if [[ ! "$wait_commit" =~ ^[0-9a-f]{40}$ ]]; then
          log_err "$shown: 'arch_wait.commit' must be a commit id of 40 hex digits: ${wait_commit@Q}"
          ((errors++))
        fi
        if [[ -z "$wait_arches" ]] || ! arch_list_ok "$wait_arches"; then
          log_err "$shown: 'arch_wait.arches' must name arches other than 'x86_64', separated by single spaces: ${wait_arches@Q}"
          ((errors++))
        fi
      fi
      wait_version=$(pkg_get "$file" '.arch_wait.version')
      since=$(pkg_get "$file" '.arch_wait.since')
      if ! validate_pkgver "$wait_version" 2>/dev/null; then
        log_err "$shown: 'arch_wait.version' must hold a digit and at most 64 characters of A-Za-z0-9 . _ +: ${wait_version@Q}"
        ((errors++))
      fi
      now=$(date -u +%Y-%m-%dT%H:%M:%SZ) || return 1
      if ! valid_time "$since"; then
        log_err "$shown: 'arch_wait.since' must be a UTC time YYYY-MM-DDTHH:MM:SSZ: ${since@Q}"
        ((errors++))
      elif [[ "$since" > "$now" ]]; then
        log_err "$shown: 'arch_wait.since' is later than now: $since"
        ((errors++))
      fi
    fi
  fi

  local pkgver_format="" formatted unformatted
  tag=$(pkg_get "$file" '.pkgver_format | tag') || return 1
  if [[ "$tag" != "!!null" ]]; then
    pkgver_format=$(pkg_get "$file" '.pkgver_format')
    formatted=$(pkg_get "$file" '.current // ""')
    unformatted=$(_unformat_version "$formatted" "$pkgver_format") || return 1
    if [[ ! "$pkgver_format" =~ ^[A-Za-z0-9._+]*%s[A-Za-z0-9._+]*$ ]]; then
      log_err "$shown: 'pkgver_format' must hold %s once, with only A-Za-z0-9 . _ + around it"
      ((errors++))
    elif [[ -n "$formatted" && -z "$unformatted" ]]; then
      log_err "$shown: 'current' $formatted does not fit 'pkgver_format' '$pkgver_format'"
      ((errors++))
    fi
  fi

  local alerts_tag alert_count i requires
  alerts_tag=$(pkg_get "$file" '.alerts | tag')
  if [[ "$alerts_tag" == "!!seq" ]]; then
    alert_count=$(pkg_get "$file" '.alerts | length')
    for ((i = 0; i < alert_count; i++)); do
      validate_alert "$file" "$i" "$pkgver_format" "$strategy" "$dash_set" || ((errors++))
    done
    local -A requires_seen=()
    local value
    requires=$(pkg_get "$file" '.alerts | to_entries[] | select((.value | tag) == "!!map" and (.value | has("requires")) and (.value.requires | tag) == "!!str") | [(.key | tostring), .value.requires] | join("\t")') || return 1
    while IFS=$'\t' read -r i value; do
      [[ -n "$value" ]] || continue
      if [[ -n "${requires_seen[$value]:-}" ]]; then
        log_err "$shown: 'alerts[$i].requires': '$value' is set twice"
        ((errors++))
      fi
      requires_seen[$value]=1
    done <<<"$requires"
  elif [[ "$alerts_tag" != "!!null" ]]; then
    log_err "$shown: 'alerts' must be a list"
    ((errors++))
  fi

  validate_python "$file" "$strategy" || ((errors++))
  validate_ruby "$file" "$strategy" || ((errors++))

  local branch
  tag=$(pkg_get "$file" '.upstream.branch | tag') || return 1
  if [[ "$tag" != "!!null" ]]; then
    branch=$(pkg_get "$file" '.upstream.branch')
    # git clone would read a name that starts with - as an option
    if ! git check-ref-format --branch "$branch" >/dev/null 2>&1; then
      log_err "$shown: 'upstream.branch' is not a valid branch name: $branch"
      ((errors++))
    fi
  fi

  local describe=""
  tag=$(pkg_get "$file" '.upstream.describe | tag') || return 1
  if [[ "$tag" != "!!null" ]]; then
    describe=$(pkg_get "$file" '.upstream.describe')
    if [[ "$describe" != tags && "$describe" != annotated ]]; then
      log_err "$shown: 'upstream.describe' must be 'tags' or 'annotated': $describe"
      ((errors++))
    fi
  fi

  local tag_prefix
  tag=$(pkg_get "$file" '.upstream.tag_prefix | tag') || return 1
  if [[ "$tag" != "!!null" ]]; then
    tag_prefix=$(pkg_get "$file" '.upstream.tag_prefix')
    if [[ -z "$describe" ]]; then
      log_err "$shown: 'upstream.tag_prefix' applies with 'upstream.describe' only"
      ((errors++))
    elif [[ ! "$tag_prefix" =~ ^[A-Za-z0-9._+/-]+$ ]]; then
      log_err "$shown: 'upstream.tag_prefix' may hold A-Za-z0-9._+/- only: $tag_prefix"
      ((errors++))
    fi
  fi

  local nightly_tag_regex has
  nightly_tag_regex=$(pkg_get "$file" '.upstream.nightly_tag_regex // ""')
  if [[ -n "$nightly_tag_regex" ]]; then
    has=$(pkg_get "$file" '.upstream | (has("nightly_tag") or has("channel"))') || return 1
    if [[ "$has" == true ]]; then
      log_err "$shown: 'upstream.nightly_tag_regex' takes the place of 'nightly_tag' and 'channel'"
      ((errors++))
    elif ! ere_valid "$nightly_tag_regex"; then
      log_err "$shown: 'upstream.nightly_tag_regex' is not valid ERE regex: $nightly_tag_regex"
      ((errors++))
    fi
  fi

  local prerelease
  if ! flag_ok "$file" .upstream.prerelease; then
    log_err "$shown: 'upstream.prerelease' must be 'true' or 'false'"
    ((errors++))
  # Semver pre-releases always hold a dash
  elif prerelease=$(pkg_bool "$file" .upstream.prerelease 2>/dev/null) && [[ "$prerelease" == true && "$dash_set" == false ]]; then
    log_err "$shown: 'upstream.prerelease' needs 'pkgver_dash'"
    ((errors++))
  fi

  if ! flag_ok "$file" .upstream.testing; then
    log_err "$shown: 'upstream.testing' must be 'true' or 'false'"
    ((errors++))
  fi

  # --- Strategy-specific fields ---

  # The checks of tag_version_regex, tag_version_replace and github-nightly read the version source
  local tag_version_regex nightly_source=tag
  if [[ "$strategy" == github-nightly ]]; then
    nightly_source=$(pkg_get "$file" '.upstream.version_source // "tag"') || return 1
  fi

  # Validate optional tag_version_regex
  tag_version_regex=$(pkg_get "$file" '.upstream.tag_version_regex // ""')
  if [[ -n "$tag_version_regex" && "$tag_version_regex" != "null" ]]; then
    if [[ "$nightly_source" != "tag" ]]; then
      log_err "$shown: 'upstream.tag_version_regex' applies to 'version_source: tag' only"
      ((errors++))
    # The regex needs a capture group
    elif ! grep -qE '\([^)]*\)' <<<"$tag_version_regex"; then
      log_err "$shown: 'upstream.tag_version_regex' must contain a capture group (): $tag_version_regex"
      ((errors++))
    # tag_versions needs a regex that bash compiles
    elif ! ere_valid "$tag_version_regex"; then
      log_err "$shown: 'upstream.tag_version_regex' is not valid ERE regex: $tag_version_regex"
      ((errors++))
    fi
  fi

  local tag_version_replace
  tag_version_replace=$(pkg_get "$file" '.upstream.tag_version_replace // ""')
  if [[ -n "$tag_version_replace" ]]; then
    if [[ "$nightly_source" != "tag" ]]; then
      log_err "$shown: 'upstream.tag_version_replace' applies to 'version_source: tag' only"
      ((errors++))
    elif [[ -z "$tag_version_regex" ]]; then
      log_err "$shown: 'upstream.tag_version_replace' needs 'upstream.tag_version_regex'"
      ((errors++))
    elif [[ ! "$tag_version_replace" =~ ^([A-Za-z0-9._+]|\\[1-9p])+$ ]]; then
      log_err "$shown: 'upstream.tag_version_replace' may hold only A-Za-z0-9 . _ +, \\1 to \\9 and \\p: $tag_version_replace"
      ((errors++))
    elif [[ "$strategy" != "github-nightly" && "$tag_version_replace" == *'\p'* ]]; then
      log_err "$shown: 'upstream.tag_version_replace' holds \\p, which only 'github-nightly' fills"
      ((errors++))
    # $regex|^ fills BASH_REMATCH with every group from the empty string and 0 stands for
    # the time of \p, so tag_version_fill finds a missing group as it does at run time
    elif ere_valid "$tag_version_regex" &&
      ! { [[ "" =~ $tag_version_regex|^ ]] && tag_version_fill "$tag_version_replace" 0 >/dev/null 2>&1; }; then
      log_err "$shown: 'upstream.tag_version_replace' names a group 'tag_version_regex' does not have: $tag_version_replace"
      ((errors++))
    fi
  fi

  # Value from a release asset name, see https://aurtomator.dev/features/asset-values/;
  # $regex|^ matches the empty string and fills BASH_REMATCH with every group of the regex
  local asset_regex_tag asset_var_tag asset_regex current_asset groups=0
  asset_regex_tag=$(pkg_get "$file" '.upstream.asset_regex | tag')
  asset_var_tag=$(pkg_get "$file" '.upstream.asset_var | tag')
  if [[ "$asset_regex_tag" != "!!null" || "$asset_var_tag" != "!!null" ]]; then
    asset_regex=$(pkg_get "$file" '.upstream.asset_regex')
    if [[ "$asset_regex_tag" == "!!str" ]] && ere_valid "$asset_regex" && [[ "" =~ $asset_regex|^ ]]; then
      groups=$((${#BASH_REMATCH[@]} - 1))
    fi
    if [[ "$asset_regex_tag" == "!!null" || "$asset_var_tag" == "!!null" ]]; then
      log_err "$shown: 'upstream.asset_regex' and 'upstream.asset_var' go together"
      ((errors++))
    elif ((groups != 1)); then
      log_err "$shown: 'upstream.asset_regex' must be an ERE that bash accepts, with exactly one capture group: $asset_regex"
      ((errors++))
    fi
    pkg_asset_var "$file" >/dev/null || ((errors++))
  fi
  tag=$(pkg_get "$file" '.current_asset | tag') || return 1
  if [[ "$tag" != "!!null" ]]; then
    current_asset=$(pkg_get "$file" '.current_asset')
    if [[ "$asset_var_tag" == "!!null" ]]; then
      log_err "$shown: 'current_asset' needs 'upstream.asset_var'"
      ((errors++))
    elif ! validate_asset_value "$current_asset" 2>/dev/null; then
      log_err "$shown: 'current_asset' must start with a letter or a digit and hold only A-Za-z0-9 . _ + ~ -: ${current_asset@Q}"
      ((errors++))
    fi
  fi
  local source_key aur_field
  for source_key in current_source accept_moved; do
    aur_field=""
    [[ "$source_key" != accept_moved ]] || aur_field=", with 'aur' (40 lowercase hex digits) beside them"
    tag=$(pkg_get "$file" ".$source_key | tag") || return 1
    if [[ "$tag" != "!!null" ]] && ! source_map_ok "$file" "$source_key"; then
      log_err "$shown: '$source_key' must be a map of 'commit' (40 lowercase hex digits), 'assets' (64 lowercase hex digits) or both$aur_field"
      ((errors++))
    fi
  done

  local date_format version_source sample width_re='%[-_0^#+]*[1-9]'
  date_format=$(pkg_get "$file" '.upstream.date_format')
  # date pads a field to any width it is given
  if [[ "$date_format" != "null" ]] && { ((${#date_format} > 32)) || [[ "$date_format" =~ $width_re ]]; }; then
    log_err "$shown: 'upstream.date_format' must hold at most 32 characters and no field width such as %10d: ${date_format@Q}"
    ((errors++))
  elif [[ "$date_format" != "null" ]]; then
    version_source=$(pkg_get "$file" '.upstream.version_source // "tag"')
    sample=$(date -u -d 2026-01-02 +"$date_format")
    if [[ "$version_source" != "tag_date" && "$version_source" != "published_date" &&
      ! ("$version_source" == "tag" && "$tag_version_replace" == *'\p'*) ]]; then
      log_err "$shown: 'upstream.date_format' applies to 'version_source' 'tag_date' and 'published_date' and to \\p in 'tag_version_replace'"
      ((errors++))
    elif ! validate_pkgver "$sample" 2>/dev/null; then
      log_err "$shown: 'upstream.date_format' must give a valid version, it gives ${sample@Q}"
      ((errors++))
    fi
  fi

  # Strategies put these fields into URL paths, where dot segments and characters such as
  # [ ? # change the request
  local field value bad_ref='[[:space:][:cntrl:]~^:?*[\]'
  for field in project registry pin_from tag nightly_tag repology archpkg; do
    value=$(pkg_get "$file" ".upstream.$field // \"\"")
    [[ -n "$value" && "$value" != "null" ]] || continue
    case "$field" in
      # kde-tarball takes tarball names, which its own rule below holds
      project)
        [[ "$strategy" != kde-tarball ]] || continue
        if [[ ! "$value" =~ ^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$ || "/$value/" == */./* || "/$value/" == */../* ]]; then
          log_err "$shown: 'upstream.project' must be names of A-Za-z0-9._- joined by /, none of them . or ..: ${value@Q}"
          ((errors++))
        fi
        ;;
      registry)
        if [[ ! "$value" =~ ^(@[A-Za-z0-9._~-]+/)?[A-Za-z0-9._~-]+$ || "/${value#@}/" == */./* || "/${value#@}/" == */../* ]]; then
          log_err "$shown: 'upstream.registry' must be a package name of A-Za-z0-9._~-, after an @scope/ at most, neither of them . or ..: ${value@Q}"
          ((errors++))
        fi
        ;;
      pin_from)
        if ! pypi_name "$value" >/dev/null; then
          log_err "$shown: 'upstream.pin_from' must be a PyPI project name of A-Za-z0-9._- that starts and ends with a letter or digit: ${value@Q}"
          ((errors++))
        fi
        ;;
      # Repology names prefix some projects, as in ruby:rmagick
      repology)
        if [[ ! "$value" =~ ^[A-Za-z0-9@_+][A-Za-z0-9@._+:-]*$ ]]; then
          log_err "$shown: 'upstream.repology' must be a Repology project name of A-Za-z0-9@._+:-, which starts with neither . nor - nor :: ${value@Q}"
          ((errors++))
        fi
        ;;
      archpkg)
        if [[ ! "$value" =~ ^[A-Za-z0-9@_+][A-Za-z0-9@._+-]*$ ]]; then
          log_err "$shown: 'upstream.archpkg' must be an Arch package name of A-Za-z0-9@._+-, which starts with neither . nor -: ${value@Q}"
          ((errors++))
        fi
        ;;
      *)
        if [[ "$value" =~ $bad_ref || "$value" == *..* || "$value" == *@\{* ]]; then
          log_err "$shown: 'upstream.$field' must be a git tag name, without spaces, control characters, ~ ^ : ? * [ \\, .. and @{: ${value@Q}"
          ((errors++))
        fi
        ;;
    esac
  done

  case "$strategy" in
    github-release | github-tag | github-nightly)
      local project
      project=$(pkg_get "$file" '.upstream.project // ""')
      if [[ -z "$project" || "$project" == "null" ]]; then
        log_err "$shown: strategy '$strategy' requires 'upstream.project'"
        ((errors++))
      fi
      if [[ "$strategy" == github-nightly ]]; then
        local nightly_pattern
        nightly_pattern=$(pkg_get "$file" '.upstream.version_pattern // ""')
        if [[ ! "$nightly_source" =~ ^(tag|release_body|tag_date|published_date)$ ]]; then
          log_err "$shown: 'upstream.version_source' must be 'tag', 'release_body', 'tag_date' or 'published_date': $nightly_source"
          ((errors++))
        elif [[ "$nightly_source" == release_body && -z "$nightly_pattern" ]]; then
          log_err "$shown: 'upstream.version_source' 'release_body' needs 'upstream.version_pattern'"
          ((errors++))
        elif [[ "$nightly_source" == release_body ]] && ! pcre_valid "$nightly_pattern"; then
          log_err "$shown: 'upstream.version_pattern' is not valid PCRE regex: $nightly_pattern"
          ((errors++))
        fi
        if [[ "$nightly_source" != release_body && -n "$nightly_pattern" ]]; then
          log_err "$shown: 'upstream.version_pattern' applies to 'version_source' 'release_body' only"
          ((errors++))
        fi
        # Pattern A reads one fixed tag, which has no dash and so no
        # YYYY-MM-DD date
        local nightly_tag nightly_channel
        nightly_tag=$(pkg_get "$file" '.upstream.nightly_tag // "nightly"')
        nightly_channel=$(pkg_get "$file" '.upstream.channel // ""')
        if [[ "$nightly_source" == tag_date && -z "$nightly_tag_regex" && -z "$nightly_channel" && "$nightly_tag" != latest && "$nightly_tag" != *-* ]]; then
          log_err "$shown: 'upstream.version_source' 'tag_date' reads the date in the tag name, and the fixed tag '$nightly_tag' has none; use 'published_date', or a 'nightly_tag' prefix with a dash for dated tags"
          ((errors++))
        fi
        # nightly_tag: latest wins over channel, and channel over any other tag
        has=$(pkg_get "$file" '.upstream | (has("nightly_tag") and has("channel"))') || return 1
        if [[ "$has" == true ]]; then
          if [[ "$nightly_tag" == latest ]]; then
            log_err "$shown: 'upstream.nightly_tag: latest' takes the place of 'channel'"
          else
            log_err "$shown: 'upstream.channel' takes the place of 'nightly_tag'"
          fi
          ((errors++))
        fi
      fi
      ;;
    github-asset)
      local project tag assets_type assets_count=0
      project=$(pkg_get "$file" '.upstream.project // ""')
      tag=$(pkg_get "$file" '.upstream.tag // ""')
      assets_type=$(pkg_get "$file" '.upstream.assets | tag')
      if [[ -z "$project" || "$project" == "null" ]]; then
        log_err "$shown: strategy 'github-asset' requires 'upstream.project'"
        ((errors++))
      fi
      if [[ -z "$tag" || "$tag" == "null" ]]; then
        log_err "$shown: strategy 'github-asset' requires 'upstream.tag'"
        ((errors++))
      fi
      if [[ "$assets_type" == "!!seq" ]]; then
        assets_count=$(pkg_get "$file" '.upstream.assets | length') || return 1
      fi
      if [[ "$assets_type" != "!!seq" || "$assets_count" -eq 0 ]]; then
        log_err "$shown: strategy 'github-asset' requires 'upstream.assets' as a non-empty list"
        ((errors++))
      fi
      ;;
    gitlab-tag | gitea-tag | gitea-release)
      local host project
      host=$(pkg_get "$file" '.upstream.host // ""')
      project=$(pkg_get "$file" '.upstream.project // ""')
      if [[ -z "$host" || "$host" == "null" ]]; then
        log_err "$shown: strategy '$strategy' requires 'upstream.host'"
        ((errors++))
      elif [[ ! "$host" =~ ^[A-Za-z0-9.-]+(:[0-9]{1,5})?$ ]]; then
        log_err "$shown: 'upstream.host' must be a host name, with a port or none: ${host@Q}"
        ((errors++))
      fi
      if [[ -z "$project" || "$project" == "null" ]]; then
        log_err "$shown: strategy '$strategy' requires 'upstream.project'"
        ((errors++))
      fi
      ;;
    git-tag)
      local url
      url=$(pkg_get "$file" '.upstream.url // ""')
      if [[ -z "$url" || "$url" == "null" ]]; then
        log_err "$shown: strategy 'git-tag' requires 'upstream.url'"
        ((errors++))
      elif [[ "$url" != https://* ]]; then
        log_err "$shown: 'upstream.url' must use HTTPS: $url"
        ((errors++))
      elif [[ "$url" =~ ^https://[^/?#]*@ ]]; then
        log_err "$shown: 'upstream.url' must hold no user name: ${url@Q}"
        ((errors++))
      elif [[ ! "$url" =~ ^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?([/?#]|$) ]]; then
        log_err "$shown: 'upstream.url' must name its host after https:// in ASCII letters, digits, dots and dashes, with a port at most: ${url@Q}"
        ((errors++))
      fi
      ;;
    git-latest)
      local upstream_type
      upstream_type=$(pkg_get "$file" '.upstream.type // ""')
      if [[ -z "$upstream_type" || "$upstream_type" == "null" ]]; then
        log_err "$shown: strategy 'git-latest' requires 'upstream.type'"
        ((errors++))
      else
        case "$upstream_type" in
          github)
            local project
            project=$(pkg_get "$file" '.upstream.project // ""')
            if [[ -z "$project" || "$project" == "null" ]]; then
              log_err "$shown: 'git-latest' 'type: github' requires 'upstream.project'"
              ((errors++))
            fi
            ;;
          gitlab)
            local host project
            host=$(pkg_get "$file" '.upstream.host // ""')
            project=$(pkg_get "$file" '.upstream.project // ""')
            if [[ -z "$host" || "$host" == "null" ]]; then
              log_err "$shown: 'git-latest' 'type: gitlab' requires 'upstream.host'"
              ((errors++))
            elif [[ ! "$host" =~ ^[A-Za-z0-9.-]+(:[0-9]{1,5})?$ ]]; then
              log_err "$shown: 'upstream.host' must be a host name, with a port or none: ${host@Q}"
              ((errors++))
            fi
            if [[ -z "$project" || "$project" == "null" ]]; then
              log_err "$shown: 'git-latest' 'type: gitlab' requires 'upstream.project'"
              ((errors++))
            fi
            ;;
          git)
            local url
            url=$(pkg_get "$file" '.upstream.url // ""')
            if [[ -z "$url" || "$url" == "null" ]]; then
              log_err "$shown: 'git-latest' 'type: git' requires 'upstream.url'"
              ((errors++))
            elif [[ "$url" != https://* ]]; then
              log_err "$shown: 'upstream.url' must use HTTPS: $url"
              ((errors++))
            elif [[ "$url" =~ ^https://[^/?#]*@ ]]; then
              log_err "$shown: 'upstream.url' must hold no user name: ${url@Q}"
              ((errors++))
            elif [[ ! "$url" =~ ^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?([/?#]|$) ]]; then
              log_err "$shown: 'upstream.url' must name its host after https:// in ASCII letters, digits, dots and dashes, with a port at most: ${url@Q}"
              ((errors++))
            fi
            ;;
          *)
            log_err "$shown: 'git-latest' unknown type '$upstream_type' (valid: 'github', 'gitlab', 'git')"
            ((errors++))
            ;;
        esac
        # Each type reads its own of host, project and url
        local has_host has_project has_url
        has=$(pkg_get "$file" '.upstream | [has("host"), has("project"), has("url")] | join(" ")') || return 1
        read -r has_host has_project has_url <<<"$has"
        if [[ "$upstream_type" =~ ^(github|git)$ && "$has_host" == true ]]; then
          log_err "$shown: 'upstream.host' applies to 'type: gitlab' only"
          ((errors++))
        fi
        if [[ "$upstream_type" == git && "$has_project" == true ]]; then
          log_err "$shown: 'upstream.project' applies to 'type: github' and 'type: gitlab' only"
          ((errors++))
        fi
        if [[ "$upstream_type" =~ ^(github|gitlab)$ && "$has_url" == true ]]; then
          log_err "$shown: 'upstream.url' applies to 'type: git' only"
          ((errors++))
        fi
      fi
      # The strategy prints r<count>.<hash>, or <tag>.r<count>.g<hash> with upstream.describe,
      # which vercmp reads as newer, so a current of the other form breaks every check
      local current printed describe_re
      current=$(pkg_get "$file" '.current // ""')
      printed=$current
      [[ -z "$pkgver_format" ]] || printed=$unformatted
      if [[ -n "$describe" ]]; then
        # Tags with -g inside take the r of the count before that part, as in the recipe of the guidelines
        describe_re='^([A-Za-z0-9._+]+\.r[0-9]+|([A-Za-z0-9._+]+\.)?r[A-Za-z0-9._+]*\.g[A-Za-z0-9._+]*\.[0-9]+)\.g[0-9a-f]+$'
        if [[ -n "$printed" && ! "$printed" =~ $describe_re ]]; then
          log_err "$shown: 'current' must be <tag>.r<count>.g<hash> for 'git-latest' with 'upstream.describe', the form the strategy prints: $current"
          ((errors++))
        fi
      elif [[ -n "$printed" && ! "$printed" =~ ^r[0-9]+\.[0-9a-f]+$ ]]; then
        log_err "$shown: 'current' must be r<count>.<hash> for 'git-latest', the form the strategy prints: $current"
        ((errors++))
      fi
      ;;
    pypi | npm | crates | rubygems)
      local registry
      registry=$(pkg_get "$file" '.upstream.registry // ""')
      if [[ -z "$registry" || "$registry" == "null" ]]; then
        log_err "$shown: strategy '$strategy' requires 'upstream.registry'"
        ((errors++))
      fi
      ;;
    webpage-scrape)
      local url pattern
      url=$(pkg_get "$file" '.upstream.url // ""')
      pattern=$(pkg_get "$file" '.upstream.pattern // ""')
      if [[ -z "$url" || "$url" == "null" ]]; then
        log_err "$shown: strategy 'webpage-scrape' requires 'upstream.url'"
        ((errors++))
      elif [[ "$url" != https://* ]]; then
        log_err "$shown: 'upstream.url' must use HTTPS: $url"
        ((errors++))
      elif [[ "$url" =~ ^https://[^/?#]*@ ]]; then
        log_err "$shown: 'upstream.url' must hold no user name: ${url@Q}"
        ((errors++))
      elif [[ ! "$url" =~ ^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?([/?#]|$) ]]; then
        log_err "$shown: 'upstream.url' must name its host after https:// in ASCII letters, digits, dots and dashes, with a port at most: ${url@Q}"
        ((errors++))
      fi
      if [[ -z "$pattern" || "$pattern" == "null" ]]; then
        log_err "$shown: strategy 'webpage-scrape' requires 'upstream.pattern'"
        ((errors++))
      else
        # The strategy prints the first group of each match, and |^ makes the empty text
        # match, so BASH_REMATCH holds one entry per group
        if ! ere_valid "$pattern"; then
          log_err "$shown: 'upstream.pattern' is not valid ERE regex: $pattern"
          ((errors++))
        elif [[ "" =~ $pattern|^ ]] && ((${#BASH_REMATCH[@]} < 2)); then
          log_err "$shown: 'upstream.pattern' must contain a capture group: $pattern"
          ((errors++))
        fi
      fi
      # curl would send the text after a line break as a header of its own
      local user_agent
      user_agent=$(pkg_get "$file" '.upstream.user_agent // ""')
      if [[ -n "$user_agent" ]] && ! (LC_ALL=C && [[ "$user_agent" =~ ^[[:print:]]+$ ]]); then
        log_err "$shown: 'upstream.user_agent' must hold printable ASCII only: ${user_agent@Q}"
        ((errors++))
      fi
      ;;
    archpkg | repology)
      # No required strategy-specific fields
      ;;
    kde-tarball)
      local project path
      project=$(pkg_get "$file" '.upstream.project // ""')
      path=$(pkg_get "$file" '.upstream.path // ""')
      if [[ -n "$project" && ! "$project" =~ ^[A-Za-z0-9][A-Za-z0-9@._+-]*$ ]]; then
        log_err "$shown: 'upstream.project' must be a tarball name of A-Za-z0-9@._+-: $project"
        ((errors++))
      fi
      # The path ends up in https://download.kde.org/<path>/. Segments that
      # start with a dot would allow ..
      if [[ -n "$path" && ! "$path" =~ ^[A-Za-z0-9_+-][A-Za-z0-9._+-]*(/[A-Za-z0-9_+-][A-Za-z0-9._+-]*)*$ ]]; then
        log_err "$shown: 'upstream.path' must be a directory on download.kde.org, such as unstable/alkimia: $path"
        ((errors++))
      fi
      ;;
  esac

  if [[ "$errors" -gt 0 ]]; then
    return 1
  fi
  return 0
}

# Succeed when the requires rules can read the requirements of package file $1, which the check of each
# new version reads: the AUR .SRCINFO, the python or ruby key and the release of the current version
requirements_ok() {
  requires_check "$1" && return 0
  log_err "$(shown_file "$1"): the 'requires' rules cannot read its requirements, see https://aurtomator.dev/features/update-alerts/"
  return 1
}

# Package bases that the info request of aur_bases found in the AUR
declare -A AUR_BASES=()

# Add to AUR_BASES the bases of the packages among names $@ that the AUR knows, with one info request
# for each 100 names; the request finds packages by pkgname, and aur_base_ok checks the other names
aur_bases() {
  local query name answer bases base count=0
  while ((count < $#)); do
    query=""
    for name in "${@:count+1:100}"; do
      query+="&arg[]=${name//+/%2B}"
    done
    count=$((count + 100))
    if ! answer=$(http_get_json "https://aur.archlinux.org/rpc/v5/info?${query#&}") ||
      ! bases=$(yq -p json -r '.results[]?.PackageBase // ""' <<<"$answer"); then
      log_warn "https://aur.archlinux.org/rpc/v5/info could not be read, so each package base gets a clone of its AUR repository"
      continue
    fi
    while IFS= read -r base; do
      [[ -z "$base" ]] || AUR_BASES[$base]=1
    done <<<"$bases"
  done
}

# Fail when the AUR has no package base of package file $1. Bases outside AUR_BASES get a clone of
# their AUR repository, which the AUR serves empty for a name it lacks
aur_base_ok() {
  local name rc=0
  local -x AURTOMATOR_RUN_CACHE
  name=$(package_name "$1") || return 1
  [[ -z "${AUR_BASES[$name]:-}" ]] || return 0
  AURTOMATOR_RUN_CACHE=$(mktemp -d) || return 1
  aur_srcinfo "$name" >/dev/null || rc=$?
  rm -rf -- "$AURTOMATOR_RUN_CACHE"
  if ((rc == 3)); then
    log_err "$(shown_file "$1"): the AUR has no package base '$name', so its runs fail"
  fi
  ((rc == 0))
}

# Print the package names of package files $@
file_names() {
  local file
  for file in "$@"; do
    file=${file##*/}
    printf '%s\n' "${file%.yml}"
  done
}

# Run command $2 and its arguments under timeout $1, which ends its children as well
bounded() {
  timeout --kill-after=30 "$1" "${@:2}"
}

# Run the requires rules of package file $1 as the check runs them, within CHECK_TIMEOUT and with imports
# ending 10 s before it, and print their time and notes; exit 3 when imports ends there
rules_package() {
  local file=$1 shown out err errors message start tenths rc=0 action note
  local -x RULES_DEADLINE="" AURTOMATOR_RUN_CACHE=""
  shown=$(shown_file "$file")
  err=$(mktemp) || return 1
  AURTOMATOR_RUN_CACHE=$(mktemp -d) || return 1
  RULES_DEADLINE=$((EPOCHSECONDS + CHECK_TIMEOUT - 10))
  start=${EPOCHREALTIME/[.,]/}
  # shellcheck disable=SC2016
  out=$(bounded "$CHECK_TIMEOUT" bash -c 'source "$1/scripts/lib.sh" && requires_rules "$2"' _ "$AURTOMATOR_DIR" "$file" 2>"$err") || rc=$?
  tenths=$(((${EPOCHREALTIME/[.,]/} - start + 50000) / 100000))
  errors=$(<"$err")
  message=$(LC_ALL=C sed 's/^❌  //' -- "$err")
  rm -rf -- "$err" "$AURTOMATOR_RUN_CACHE"
  case $rc in
    0) [[ -z "$errors" ]] || printf '%s\n' "$errors" >&2 ;;
    4)
      [[ -n "$RULES_WARN" ]] || log_info "$shown: no 'requires' rule applies"
      return 0
      ;;
    124 | 137)
      log_err "$shown: 'requires' rules: timed out after $CHECK_TIMEOUT s"
      return 1
      ;;
    *)
      log_err "$shown: 'requires' rules: ${message:-failed}"
      return 1
      ;;
  esac
  log_info "$shown: 'requires' rules in $((tenths / 10)).$((tenths % 10)) s"
  while IFS=$'\t' read -r action note; do
    [[ -z "$action" ]] || log_info "$shown: $action: $note"
  done <<<"$out"
  if [[ "$out" == *'imports: not read within the time of the rules'* ]]; then
    log_err "$shown: 'requires' rules: 'imports' not read within the $CHECK_TIMEOUT s of the rules$(skip_hint "$file")"
    return 3
  fi
  [[ -n "$RULES_WARN" ]] || return 0
  if ((tenths * 2 > CHECK_TIMEOUT * 10)); then
    log_warn "$shown: the 'requires' rules take $((tenths / 10)).$((tenths % 10)) s on this machine, more than half of the $CHECK_TIMEOUT s they get in CI. CI runners are slower than most machines, so this package can run out of time there$(skip_hint "$file")."
  fi
  if [[ "$out" == *'imports: pacman has no files database, not read'* ]]; then
    log_warn "$shown: pacman has no files database, so 'imports' reads nothing and its time says nothing; 'sudo pacman -Fy' downloads it."
  fi
}

# Print the hint on python.skip for package file $1 when it has a Python side
skip_hint() {
  local strategy tag
  # The hint is part of a message, and yq names its own failure
  strategy=$(pkg_get "$1" .strategy) && tag=$(pkg_get "$1" '.python | tag') || return 0
  if [[ "$strategy" == pypi || "$tag" == '!!map' ]]; then
    echo "; 'python.skip' leaves out directories that the package does not install"
  fi
}

# Check package file number $1 of CHECKED into CHECK_OUT: its syntax, its requirements too with $2 1, or
# its requires rules with $2 rules; the exit code goes into a file beside it after the text
check_package() {
  local rc=0
  case $2 in
    rules) rules_package "${CHECKED[$1]}" ;;
    1) validate_pkg "${CHECKED[$1]}" && aur_base_ok "${CHECKED[$1]}" && requirements_ok "${CHECKED[$1]}" ;;
    *) validate_pkg "${CHECKED[$1]}" ;;
  esac >"$CHECK_OUT/$1" 2>&1 || rc=$?
  printf '%s\n' "$rc" >"$CHECK_OUT/$1.rc.part"
  mv -- "$CHECK_OUT/$1.rc.part" "$CHECK_OUT/$1.rc"
}

# Print the text of each check that ended, from number NEXT on and in order, and count failed ones in
# failed, and in LATE_FILES for exit code 3 of rules_package and FAILED_FILES for the others
print_done() {
  local rc
  while ((NEXT < ${#CHECKED[@]})) && [[ -f "$CHECK_OUT/$NEXT.rc" ]]; do
    cat -- "$CHECK_OUT/$NEXT" >&2
    rc=$(<"$CHECK_OUT/$NEXT.rc")
    if [[ "$rc" != 0 ]]; then
      failed=$((failed + 1))
      if [[ "$rc" == 3 ]]; then
        LATE_FILES+=("${CHECKED[NEXT]}")
      else
        FAILED_FILES+=("${CHECKED[NEXT]}")
      fi
    fi
    NEXT=$((NEXT + 1))
  done
}

# Set ENDED to the number of checks that wrote their exit code into CHECK_OUT
ended_checks() {
  local codes=("$CHECK_OUT"/*.rc)
  ENDED=0
  [[ ! -e "${codes[0]}" ]] || ENDED=${#codes[@]}
}

# Check the files of CHECKED, $1 at a time, as check_package does with $2, and start no check after
# second $3 of the script, when set; LAUNCHED counts the checks started
check_files() {
  local i
  [[ -z "${CHECK_OUT:-}" ]] || rm -rf -- "$CHECK_OUT"
  CHECK_OUT=$(mktemp -d)
  trap 'rm -rf -- "$CHECK_OUT"' EXIT
  if [[ -n "$2" ]]; then
    export AURTOMATOR_PACE_DIR="$CHECK_OUT/pace"
    mkdir -- "$AURTOMATOR_PACE_DIR"
  fi
  NEXT=0 LAUNCHED=0
  for i in "${!CHECKED[@]}"; do
    # Ended checks leave their .rc whatever wait -n saw, and 127 means that no check runs
    while ended_checks && ((i - ENDED >= $1)); do
      wait -n || (($? != 127)) || break
    done
    [[ -z "$3" ]] || ((SECONDS < $3)) || break
    check_package "$i" "$2" &
    LAUNCHED=$((i + 1))
    print_done
  done
  wait
  print_done
  # Subshells that end early, as set -u ends them, write no result, and check-all.sh stops the run
  # at an exit code above 1
  if ((NEXT < LAUNCHED)); then
    log_err "$(shown_file "${CHECKED[NEXT]}"): its check ended without a result"
    exit 2
  fi
}

# Set NAMES to the package names of file $1, one a line, or exit on a line that is no name
read_names() {
  local name
  NAMES=()
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    if [[ ! "$name" =~ ^[a-z0-9][a-z0-9.+_-]*$ ]]; then
      log_err "$1: ${name@Q} is no package name"
      exit 1
    fi
    NAMES+=("$name")
  done <"$1"
}

# Set PASSED to the files of CHECKED whose check started and passed
passed_files() {
  local file
  local -A refused=()
  for file in "${FAILED_FILES[@]}"; do
    refused[$file]=1
  done
  PASSED=()
  for file in "${CHECKED[@]:0:LAUNCHED}"; do
    [[ -n "${refused[$file]:-}" ]] || PASSED+=("$file")
  done
}

# Run the requires rules of the files of PASSED, as many at a time as the machine has cores
check_rules() {
  local cores
  ((${#PASSED[@]} > 0)) || return 0
  CHECKED=("${PASSED[@]}")
  cores=$(nproc) || return 1
  check_files "$cores" rules ""
}

# Check each entry of maintainers/ directory $1 as verify takes it, and count the bad ones in BAD_KEYS
check_maintainers() {
  local dir="$1" ring path entry why
  local -a paths
  BAD_KEYS=0
  [[ -e "$dir" || -L "$dir" ]] || return 0
  if [[ -L "$dir" || ! -d "$dir" ]]; then
    log_err "maintainers/: a link or no directory, so verify trusts none of its keys"
    BAD_KEYS=1
    return 0
  fi
  nul_fields paths find "$dir" -mindepth 1 -maxdepth 1 -print0 || exit 1
  if ((${#paths[@]} > AUR_MAINTAINERS_MAX)); then
    log_err "maintainers/: ${#paths[@]} entries, past the $AUR_MAINTAINERS_MAX that verify takes"
    BAD_KEYS=1
    return 0
  fi
  ring=$(mktemp -d)
  if ! _pgp_ring "$ring/pgp"; then
    pgp_end "$ring/pgp"
    rm -rf -- "$ring"
    exit 1
  fi
  for path in "${paths[@]}"; do
    why=$(aur_maintainer_key "$ring/pgp" "$path") && continue
    entry=${path##*/}
    ! has_control "$entry" || entry=${entry@Q}
    log_err "maintainers/$entry: $why"
    ((BAD_KEYS++)) || true
  done
  pgp_end "$ring/pgp"
  rm -rf -- "$ring"
}

# Print a line of kind $1, a tab and the package name for each package file after it
result_lines() {
  local file
  for file in "${@:2}"; do
    file=${file##*/}
    printf '%s\t%s\n' "$1" "${file%.yml}"
  done
}

# === MAIN ===

# The other modes are those of the CI jobs
USAGE=$(usage_line validate-pkg "<package-name> | --all [--online]" \
  "<package-name> | --all [--online | <results>] | --changed <list> | --requirements <names> [<results> [--rules-later]] | --rules <names> [<results>] | --maintainers [<dir>]")
rules_later=""
if [[ "${1:-}" == --requirements && $# -eq 4 && "$4" == --rules-later ]]; then
  rules_later=1
  set -- "$1" "$2" "$3"
fi
if [[ "${1:-}" == --online || ("${1:-}" == --all && $# -gt 1 && "${2:-}" != --online && ("${2:-}" == -* || -z "${2:-}")) ||
  ("${1:-}" == --changed && $# -ne 2) ||
  ("${1:-}" =~ ^--(requirements|rules)$ && ($# -lt 2 || $# -gt 3 || "${3:-}" == --rules-later)) ||
  (! "${1:-}" =~ ^--(requirements|rules)$ && $# -gt 2) ]]; then
  echo "$USAGE" >&2
  exit 1
fi

# Modes other than --rules run on the machine of a person, where slow rules and a missing files database
# of pacman give warnings; --rules names the packages that no rule applies to
RULES_WARN=1

# The jobs of the matrix of validate.yml: the requires rules of the packages that file $2 names, one at a
# time, since rules that share the cores of a runner take longer than in the check
if [[ "${1:-}" == --rules ]]; then
  RULES_WARN=""
  CHECK_TIMEOUT=$(env_seconds AURTOMATOR_CHECK_TIMEOUT 120) || exit 1
  read_names "$2"
  FAILED_FILES=() LATE_FILES=()
  for name in "${NAMES[@]}"; do
    file=$(pkg_file "$name") || exit 1
    rc=0
    rules_package "$file" || rc=$?
    case $rc in
      0) ;;
      3) LATE_FILES+=("$file") ;;
      *) FAILED_FILES+=("$file") ;;
    esac
  done
  if [[ -n "${3:-}" ]]; then
    {
      result_lines failed "${FAILED_FILES[@]}"
      result_lines late "${LATE_FILES[@]}"
    } >"$3"
  fi
  failed=$((${#FAILED_FILES[@]} + ${#LATE_FILES[@]}))
  if ((failed > 0)); then
    log_err "'requires' rules failed: $failed/${#NAMES[@]} packages have errors"
    exit 1
  fi
  log_ok "'requires' rules of ${#NAMES[@]} packages read"
  exit 0
fi

# The online check of validate.yml: the packages that file $2 names, one a line, in order
if [[ "${1:-}" == --requirements ]]; then
  budget=$(env_seconds AURTOMATOR_VALIDATE_BUDGET 1200) || exit 1
  CHECK_TIMEOUT=$(env_seconds AURTOMATOR_CHECK_TIMEOUT 120) || exit 1
  read_names "$2"
  if ((${#NAMES[@]} == 0)); then
    [[ -z "${3:-}" ]] || : >"$3"
    log_ok "No package to check"
    exit 0
  fi
  declare -A screened=()
  if needed=$(aur_screen "$2"); then
    for name in "${NAMES[@]}"; do
      screened[$name]=1
    done
    while IFS= read -r name; do
      [[ -z "$name" ]] || unset "screened[$name]"
    done <<<"$needed"
  else
    log_warn "https://aur.archlinux.org/packages-meta-ext-v1.json.gz could not be read, so every package gets the full check"
  fi
  CHECKED=()
  for name in "${NAMES[@]}"; do
    [[ -z "${screened[$name]:-}" ]] || continue
    file=$(pkg_file "$name") || exit 1
    CHECKED+=("$file")
  done
  screened_count=${#CHECKED[@]}
  failed=0
  FAILED_FILES=() LATE_FILES=()
  output_lines bases file_names "${CHECKED[@]}" || exit 1
  aur_bases "${bases[@]}"
  check_files 8 1 "$budget"
  unchecked=("${CHECKED[@]:LAUNCHED}")
  for file in "${unchecked[@]}"; do
    log_err "$(shown_file "$file"): not checked, as the check of requirements used its $budget s"
  done
  # The packages whose requirements were read get the requires rules
  passed_files
  [[ -n "$rules_later" ]] || check_rules
  # validate.yml reads the names of the file of results
  if [[ -n "${3:-}" ]]; then
    {
      result_lines failed "${FAILED_FILES[@]}"
      result_lines late "${LATE_FILES[@]}"
      result_lines unchecked "${unchecked[@]}"
      [[ -z "$rules_later" ]] || result_lines rules "${PASSED[@]}"
    } >"$3"
  fi
  if ((failed > 0 || ${#unchecked[@]} > 0)); then
    log_err "Requirements failed: $failed/${#NAMES[@]} packages have errors, and ${#unchecked[@]} were not checked"
    exit 1
  fi
  log_ok "Requirements of ${#NAMES[@]} packages read: $screened_count with Python or Ruby in AUR depends"
  exit 0
fi

# validate.yml runs this check as builder on a copy, since gpg parses the keys
if [[ "${1:-}" == --maintainers ]]; then
  check_maintainers "${2:-${AURTOMATOR_DATA_DIR}/maintainers}"
  if ((BAD_KEYS > 0)); then
    log_err "The check of maintainers/ failed"
    exit 1
  fi
  log_ok "maintainers/ holds no entry that verify refuses"
  exit 0
fi

if [[ "${1:-}" == --all || "${1:-}" == --changed ]]; then
  pkg_files=("${AURTOMATOR_DATA_DIR}"/packages/*.yml)
  what=packages
  if [[ "$1" == --changed ]]; then
    if [[ ! -f "$2" ]]; then
      log_err "$2: no list of changed files"
      exit 1
    fi
    pkg_files=()
    what="changed packages"
    # The list holds paths of the data directory, each ended by a NUL, as git diff -z prints them
    while IFS= read -r -d '' path; do
      [[ "$path" == packages/*.yml && "$path" != packages/*/* && "$path" != packages/.* ]] || continue
      pkg_files+=("${AURTOMATOR_DATA_DIR}/$path")
    done <"$2"
  fi
  failed=0
  strays=0
  nul_fields paths find_sorted "${AURTOMATOR_DATA_DIR}/packages" -mindepth 1 -maxdepth 1 2>/dev/null
  for path in "${paths[@]}"; do
    entry="${path##*/}"
    [[ "$entry" == .gitkeep || "$entry" == example.yml.sample ]] && continue
    [[ "$entry" == *.yml && "$entry" != .* && -f "$path" && ! -L "$path" ]] && continue
    ! has_control "$entry" || entry=${entry@Q}
    log_err "packages/$entry: no run reads it, as the runs read the regular files 'packages/<name>.yml' alone"
    ((strays++)) || true
  done
  CHECKED=()
  for pkg_file in "${pkg_files[@]}"; do
    if [[ -f "$pkg_file" && ! -L "$pkg_file" ]]; then
      CHECKED+=("$pkg_file")
    fi
  done
  total=${#CHECKED[@]}
  online=""
  if [[ "$1" == --all && "${2:-}" == --online ]]; then
    online=1
    CHECK_TIMEOUT=$(env_seconds AURTOMATOR_CHECK_TIMEOUT 120) || exit 1
    output_lines bases file_names "${CHECKED[@]}" || exit 1
    aur_bases "${bases[@]}"
  fi
  FAILED_FILES=() LATE_FILES=()
  cores=$(nproc) || exit 1
  check_files "$cores" "$online" ""
  # Lines of failed, a tab, the package name, a tab and an error line of its check. Results split at
  # tabs and newlines, so a file whose stem is no package name gets no line
  if [[ "$1" == --all && -n "${2:-}" && "$2" != --online ]]; then
    for i in "${!CHECKED[@]}"; do
      rc=$(<"$CHECK_OUT/$i.rc") || exit 1
      [[ "$rc" != 0 ]] || continue
      name=${CHECKED[i]##*/}
      name=${name%.yml}
      (LC_ALL=C && [[ "$name" =~ ^[a-z0-9][a-z0-9.+_-]*$ ]]) || continue
      while IFS= read -r line; do
        [[ "$line" != "❌  "* ]] || printf 'failed\t%s\t%s\n' "$name" "${line#"❌  "}"
      done <"$CHECK_OUT/$i"
    done >"$2"
  fi
  if [[ -n "$online" ]]; then
    passed_files
    check_rules
  fi
  if [[ "$total" -eq 0 && "$strays" -eq 0 ]]; then
    if [[ "$1" == --changed ]]; then
      log_ok "No package changed"
    else
      log_warn "No packages found in packages/"
    fi
    exit 0
  fi
  if [[ "$failed" -gt 0 ]]; then
    log_err "Validation failed: $failed/$total packages have errors"
    exit 1
  fi
  ((strays == 0)) || exit 1
  log_ok "All $total $what valid"
  exit 0
fi

if [[ -z "${1:-}" ]]; then
  echo "$USAGE" >&2
  exit 1
fi
PKG_NAME=$(package_arg "$1") || exit 1
readonly PKG_NAME
PKG_FILE="$(pkg_file "$PKG_NAME")"
readonly PKG_FILE
CHECK_TIMEOUT=$(env_seconds AURTOMATOR_CHECK_TIMEOUT 120) || exit 1

aur_bases "$PKG_NAME"
if validate_pkg "$PKG_FILE" && aur_base_ok "$PKG_FILE" && requirements_ok "$PKG_FILE" && rules_package "$PKG_FILE"; then
  log_ok "$PKG_NAME: valid"
else
  exit 1
fi
