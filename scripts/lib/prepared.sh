#!/usr/bin/env bash
#
# prepared.sh - Checks of a prepared update against the AUR copy; none of them sources a file
#
# Sourced by lib.sh, after common.sh.

# The end of the messages for a line that does not take the new version as the check derives it
UNDERIVED_PART="Lines with a part of the version that the check does not derive stop here, see https://aurtomator.dev/supported-packages/#parts-of-the-version-the-check-does-not-derive-blocked"

# Succeeds when file $1 holds a NUL byte, which $(...) drops and mapfile cuts the line at,
# so the checks would compare something else; a file that cannot be read counts as one
_has_nul() {
  local kept all
  kept=$(tr -d '\000' <"$1" | wc -c) && all=$(wc -c <"$1") || return 0
  ((kept != all))
}

# Split PKGBUILD $1, with asset_var $2 if any, into lines of seven kinds without running it:
#   SKEL<TAB>line      each line, with pkgver=, pkgrel=, $2= and a top-level arch= as their name and =,
#                      and each checksum array of the leading assignments as SUMS and its name
#   PKGVER|PKGREL|ASSET|ARCH<TAB>value   the value of such a line
#   SUM<TAB>array<TAB>index<TAB>HASH|SKIP, SUMVAL<TAB>array<TAB>value   one of each per checksum
#   NOTE<TAB>text      a comment in or after a checksum array, or an empty line in one
#   BAD<TAB>text       anything else in a checksum array, and every other line that names one, comments too
#   NOEDIT<TAB>text    a pkgver=, pkgrel=, $2= or arch= line that update-pkg.sh cannot write whole
_pkgbuild_parts() {
  awk -v asset="${2:-}" '
    BEGIN { lead = 1 }
    # Succeeds when text $text is one word and at most a comment; the word may expand variables,
    # without a command, an assignment or a quote of its own inside the braces
    function one_value(text) {
      return text ~ /^([^ \t\047"\\`$;&|<>()]|\047[^\047]*\047|"([^"\\`$]|\$\{[A-Za-z0-9_][^}\047"`{$\\=]*\}|\$[A-Za-z_][A-Za-z0-9_]*)*"|\$\{[A-Za-z0-9_][^}\047"`{$\\=]*\}|\$[A-Za-z_][A-Za-z0-9_]*)+([ \t]+#.*|[ \t]*)$/
    }
    # update-pkg.sh writes these lines whole, which leaves the text around them as bash read it
    # only for one value of an assignment among the leading ones; $col is the column of the value
    function edit(col,   key) {
      key = substr($0, 1, index($0, "="))
      if (inside || (col && !one_value(substr($0, col))) || (col && seen[key]++)) print "NOEDIT\t" NR ": " $0
    }
    # bash reads indented pkgver= and pkgrel= lines among the leading ones too, which the update leaves
    lead && /^[ \t]+(pkgver|pkgrel)=/ { print "NOEDIT\t" NR ": " $0 }
    function tokens(text,   n, i, t, parts) {
      n = split(text, parts, /[ \t]+/)
      for (i = 1; i <= n; i++) {
        t = parts[i]
        if (t == "") continue
        if (t !~ /^(\047([0-9a-fA-F]+|SKIP)\047|"([0-9a-fA-F]+|SKIP)"|[0-9a-fA-F]+|SKIP)$/) {
          print "BAD\t" NR ": " t
          continue
        }
        print "SUM\t" name "\t" idx++ "\t" (t ~ /SKIP/ ? "SKIP" : "HASH")
        print "SUMVAL\t" name "\t" (t ~ /^[\047"]/ ? substr(t, 2, length(t) - 2) : t)
      }
    }
    # Succeeds when the $ at $i of $text opens ${...} without quotes, ! or another {, or $(...) of a
    # plain command, each closed on this line at its first } or ); skip is then its last character
    function dollar(text, i,   c, end, inner) {
      c = substr(text, i + 1, 1)
      skip = i
      if (c != "{" && c != "(") return 1
      end = index(substr(text, i + 2), c == "(" ? ")" : "}")
      inner = substr(text, i + 2, end - 1)
      if (!end) return 0
      if (c == "(" && inner !~ /^[A-Za-z0-9 _.,:%+=\/@-]*$/) return 0
      # The ) of a case pattern, as in $(case x in a), leaves the command open
      if (c == "(" && (" " inner " ") ~ / (case|coproc|do|done|elif|else|esac|fi|for|function|if|in|select|then|time|until|while) /) return 0
      if (c == "{" && (inner ~ /^!|[{"\047`]/ || index(inner, "$("))) return 0
      skip = i + 1 + end
      return 1
    }
    # Succeeds when line $text holds only assignments and comments, as bash reads them after
    # the quote and array that the lines before left open; aliases act only on a command word
    function plain(text,   n, i, c, word, closed) {
      # Aliases rewrite the command of a $(...), and assignments to these define them or turn them on
      if (text ~ /BASH_ALIASES|POSIXLY_CORRECT/) return 0
      n = length(text)
      word = quote == "" && !list
      for (i = 1; i <= n; i++) {
        c = substr(text, i, 1)
        if (quote == "s") {
          if (c == "\047") quote = ""
          continue
        }
        if (quote == "a") {
          if (c == "\\") i++
          else if (c == "\047") quote = ""
          continue
        }
        if (quote == "d") {
          if (c == "\\") i++
          else if (c == "\"") quote = ""
          else if (c == "`" || (c == "$" && !dollar(text, i))) return 0
          else if (c == "$") i = skip
          continue
        }
        if (c == " " || c == "\t") {
          word = 1
          closed = 0
          continue
        }
        if (closed) return 0
        if (c == "#" && (word || i == 1)) return 1
        if (word && !list) {
          if (!match(substr(text, i), /^[A-Za-z_][A-Za-z0-9_]*(\[[A-Za-z0-9_@*]*\])?[+]?=/)) return 0
          i += RLENGTH - 1
          word = 0
          if (substr(text, i + 1, 1) == "(") {
            list = 1
            word = 1
            i++
          }
          continue
        }
        word = 0
        if (c == ")" && list) {
          list = 0
          closed = 1
        } else if (c == ";" && !list) {
          word = 1
        } else if (c ~ /[()<>&|;`]/) {
          return 0
        } else if (c == "\\") {
          if (i == n) return list
          i++
        } else if (c == "\047") {
          quote = "s"
        } else if (c == "\"") {
          quote = "d"
        } else if (c == "$" && substr(text, i + 1, 1) == "\047") {
          quote = "a"
          i++
        } else if (c == "$" && substr(text, i + 1, 1) == "\"") {
          quote = "d"
          i++
        } else if (c == "$") {
          if (!dollar(text, i)) return 0
          i = skip
        }
      }
      return 1
    }
    # As in bash, a # that starts a word comments out the rest of the line, and a backslash
    # outside a comment joins the next line, which inside the parentheses only separates
    function body(text,   raw, cont, end, rest, note) {
      raw = text
      if (match(text, /(^|[ \t])#.*/)) {
        note = substr(text, RSTART)
        sub(/^[ \t]/, "", note)
        print "NOTE\t" note
        text = substr(text, 1, RSTART - 1)
      }
      cont = text == raw && text ~ /(^|[ \t])\\$/
      if (cont) text = substr(text, 1, length(text) - 1)
      end = index(text, ")")
      if (!end) {
        tokens(text)
        return 1
      }
      tokens(substr(text, 1, end - 1))
      rest = substr(text, end + 1) (cont ? "\\" : "")
      if (rest !~ /^[ \t]*$/) print "BAD\t" NR ": " rest
      return 0
    }
    in_sums && /^[ \t]*$/ { print "NOTE\t" }
    in_sums { in_sums = body($0); next }
    lead && quote == "" && !list && /^(ck|md5|sha1|sha224|sha256|sha384|sha512|b2)sums(_[A-Za-z0-9_]+)?=\(/ {
      name = substr($0, 1, index($0, "=") - 1)
      idx = 0
      print "SKEL\tSUMS " name
      in_sums = body(substr($0, index($0, "(") + 1))
      next
    }
    # Comments count too, since bash runs a line that starts with # after a backslash or an open quote;
    # the word checksums names no array
    { named = $0; gsub(/[Cc]hecksums/, "", named) }
    named ~ /(ck|md5|sha1|sha224|sha256|sha384|sha512|b2)sums/ { print "BAD\t" NR ": " $0 }
    { inside = !lead || quote != "" || list }
    lead && !plain($0) { lead = 0 }
    /^pkgver=/ { edit(8); print "SKEL\tpkgver="; print "PKGVER\t" substr($0, 8); next }
    /^pkgrel=/ { edit(8); print "SKEL\tpkgrel="; print "PKGREL\t" substr($0, 8); next }
    asset != "" && index($0, asset "=") == 1 {
      edit(0)
      print "SKEL\t" asset "="
      print "ASSET\t" substr($0, length(asset) + 2)
      next
    }
    /^arch=/ { edit(0); print "SKEL\tarch="; print "ARCH\t" substr($0, 6); next }
    { print "SKEL\t" $0 }
    END { if (in_sums) print "BAD\tunterminated " name }
  ' "$1"
}

# Succeeds when the parts $1 of a PKGBUILD hold no BAD line; $2 names the file in the message
_sum_parts_ok() {
  grep -q $'^BAD\t' <<<"$1" || return 0
  log_err "$2 writes checksum arrays in a form that the update does not take, see $(_docs_url supported-packages checksum-arrays-in-other-forms-blocked):"
  grep $'^BAD\t' <<<"$1" | cut -f2- >&2
  return 1
}

# Print a BAD line for each line of PKGBUILD $1 where updpkgsums ends a checksum array that bash
# keeps open: updpkgsums ends it at the first line that ends in ')', a comment included
_updpkgsums_cuts() {
  awk '
    function open(text) {
      sub(/(^|[ \t])#.*/, "", text)
      return !index(text, ")")
    }
    function check(text) {
      if (open(text) && text ~ /\)[[:blank:]]*(#.*)?$/) print "BAD\t" NR ": " $0
      return open(text)
    }
    in_sums { in_sums = check($0); next }
    /^(ck|md5|sha1|sha224|sha256|sha384|sha512|b2)sums(_[A-Za-z0-9_]+)?=\(/ {
      in_sums = check(substr($0, index($0, "(") + 1))
    }
  ' "$1"
}

# Succeeds when the parts $1 of a PKGBUILD hold no NOEDIT line; $2 names the file in the message
_edit_parts_ok() {
  grep -q $'^NOEDIT\t' <<<"$1" || return 0
  log_err "$2 has lines the update cannot rewrite: 'pkgver=', 'pkgrel=', 'arch=' and 'asset_var' lines inside a quote or an array or below a line that holds more than assignments and comments, or 'pkgver=' and 'pkgrel=' lines with more than one value and a comment, and a second or an indented 'pkgver=' or 'pkgrel=' line among the leading assignments:"
  grep $'^NOEDIT\t' <<<"$1" | cut -f2- >&2
  return 1
}

# Print the SKEL lines of parts $2 with a SUMS line for each run of checksum arrays with
# $1=runs, or one SUMS line at the place of the first array with $1=all
_merged_skel() {
  awk -v mode="$1" '
    !/^SKEL\t/ { next }
    /^SKEL\tSUMS / { if (!merged) print "SKEL\tSUMS"; merged = 1; next }
    mode == "runs" { merged = 0 }
    { print }
  ' <<<"$2"
}

# Print the SKEL lines of parts $1 without the checksum arrays of the arches $2
_arch_skel() {
  awk -F'\t' -v arches=" $2 " '
    $1 != "SKEL" { next }
    $2 ~ /^SUMS / { name = substr($2, 6); sub(/^[a-z0-9]+sums_?/, "", name) }
    $2 ~ /^SUMS / && name != "" && index(arches, " " name " ") { next }
    { print }' <<<"$1"
}

# Print the lines of PKGBUILD $1 in the checksum arrays of the arches $2 without comments with
# $3=keep, or all other lines with $3=drop, the text $4 after the last line of the last array
arch_sum_lines() {
  EXTRA="${4:-}" awk -v list="$2" -v mode="$3" '
    function ends(text) {
      if (match(text, /(^|[ \t])#.*/)) text = substr(text, 1, RSTART - 1)
      return index(text, ")") > 0
    }
    BEGIN { n = split(list, names, " "); for (i = 1; i <= n; i++) want[names[i]] = 1 }
    {
      line[NR] = $0
      text = $0
      if (!open && match($0, /^(ck|md5|sha1|sha224|sha256|sha384|sha512|b2)sums(_[A-Za-z0-9_]+)?=\(/)) {
        open = 1
        name = substr($0, 1, index($0, "=") - 1)
        sub(/^[a-z0-9]+sums_?/, "", name)
        mine = name != "" && name in want
        text = substr($0, index($0, "(") + 1)
      }
      if (open) {
        ours[NR] = mine
        last = NR
        if (ends(text)) open = 0
      }
    }
    END {
      for (i = 1; i <= NR; i++) {
        if ((ours[i] == 1) == (mode == "keep")) {
          # The AUR head lost the comments of the arrays it gets back, and updpkgsums writes none
          if (mode == "keep") {
            sub(/(^|[ \t]+)#.*/, "", line[i])
            if (line[i] ~ /^[ \t]*$/) continue
          }
          print line[i]
        }
        if (mode == "drop" && i == last) printf "%s", ENVIRON["EXTRA"]
      }
    }' "$1"
}

# Print the text of each NOTE line of parts $2 that parts $1 lacks, as often as $2 has it more,
# sorted; parts lines start with their kind and a tab, so the line = splits the two
_new_notes() {
  printf '%s\n=\n%s\n' "$1" "$2" | awk '
    $0 == "=" && !new { new = 1; next }
    !/^NOTE\t/ { next }
    !new { old[$0]++; next }
    old[$0]-- <= 0 { print substr($0, 6) }' | LC_ALL=C sort
}

# Print the checksum arrays of parts $1 wherever they stand: the name of each array and a
# line per checksum, sorted by name, arrays of one name in file order
_sum_arrays() {
  grep -E $'^(SKEL\tSUMS |SUM\t)' <<<"$1" | sort -s -t $'\t' -k2,2
}

# Print the lines of _sum_arrays of the parts $1 that belong to the arrays of
# the arches $2 with $3=keep, or to every other array with $3=drop
_arch_sum_arrays() {
  _sum_arrays "$1" | awk -F'\t' -v arches=" $2 " -v mode="$3" '
    { name = $1 == "SKEL" ? substr($2, 6) : $2; sub(/^[a-z0-9]+sums_?/, "", name) }
    (name != "" && index(arches, " " name " ") > 0) == (mode == "keep")'
}

# Print .SRCINFO $1 without the lines of the arches $2 that srcinfo_arch_lines prints: all in
# pkgbase, and in a package section those .SRCINFO $3 lacks, since a package function sets its own
_srcinfo_without() {
  awk -v list="$2" -v other="$3" '
    function arch_of(line,   key) {
      if (line ~ /^\tarch = /) return substr(line, 9)
      if (!match(line, /^\t[a-z0-9]+_[a-z0-9_]+ = /)) return ""
      key = substr(line, 2, RLENGTH - 4)
      sub(/^[a-z0-9]+_/, "", key)
      return key
    }
    BEGIN {
      n = split(list, names, " ")
      for (i = 1; i <= n; i++) out[names[i]] = 1
      while (other != "" && (getline line <other) > 0) {
        if (line ~ /^pkgname = /) section = substr(line, 11)
        else if (arch_of(line) in out) kept[section, arch_of(line)] = 1
      }
      section = ""
    }
    /^pkgname = / { section = substr($0, 11) }
    { arch = arch_of($0) }
    arch in out && (section == "" || !((section, arch) in kept)) { next }
    { print }
  ' "$1"
}

# Print the lines of PKGBUILD $1 that a prepared update keeps as they are:
# all but pkgver=, pkgrel=, the $2= line, checksum arrays and comments
_pkgbuild_text() {
  _pkgbuild_parts "$1" "${2:-}" | awk -v asset="${2:-}" '
    /^ARCH\t/ { print "arch=" substr($0, 6); next }
    !/^SKEL\t/ { next }
    { line = substr($0, 6) }
    line ~ /^(pkgver=|pkgrel=|arch=|SUMS .*)$/ || (asset != "" && line == asset "=") { next }
    line ~ /^[ \t]*#/ { next }
    { print line }
  '
}

# Fails when the .SRCINFO of AUR copy $1 holds another pkgver or pkgrel than its PKGBUILD, as pushes
# by hand without makepkg --printsrcinfo leave it: the AUR shows the version of .SRCINFO
aur_srcinfo_current() {
  local -x LC_ALL=C
  local ver rel srcinfo_ver srcinfo_rel
  # Links, missing files and a .SRCINFO without pkgver are left to the other checks
  [[ -f "$1/PKGBUILD" && ! -L "$1/PKGBUILD" && -f "$1/.SRCINFO" && ! -L "$1/.SRCINFO" ]] || return 0
  srcinfo_ver=$(srcinfo_pkgver "$1/.SRCINFO") || return 1
  [[ -n "$srcinfo_ver" ]] || return 0
  ver=$(_plain_value "$1/PKGBUILD" pkgver) || return 1
  rel=$(_plain_value "$1/PKGBUILD" pkgrel) || return 1
  srcinfo_rel=$(srcinfo_value "$1/.SRCINFO" pkgrel) || return 1
  # Values that are no literal are no version to compare, but beside a pkgver built from
  # variables a literal pkgrel still has to match the pkgrel of .SRCINFO
  if _plain_literal "$ver$rel"; then
    [[ "$ver-$rel" != "$srcinfo_ver-$srcinfo_rel" ]] || return 0
  elif ! _plain_literal "$rel" || [[ "$rel" == "$srcinfo_rel" ]]; then
    return 0
  fi
  log_err "The AUR 'PKGBUILD' has $(_shown_line "$ver-$rel") and its '.SRCINFO' $(_shown_line "$srcinfo_ver-$srcinfo_rel"), which the AUR shows; run 'makepkg --printsrcinfo > .SRCINFO' in the AUR repo and push it"
  return 1
}

# update-pkg.sh hands over the files of the AUR when the AUR has the version,
# the asset value and the arches of the update, and only then
# Args: $1=AUR copy, $2=prepared directory, $3=version, $4=asset_var, if any,
#       $5=asset value, $6=arch words of an update that changes arch=(),
#       $7=non-empty for a rebuild of an accepted moved source
# Returns: 0 for the files of the AUR at its version, 2 for files to check
#          as an update, 1 otherwise (reason on stderr)
check_handed_aur_files() {
  # Under a UTF-8 locale grep leaves out a line with a byte that is no UTF-8
  local -x LC_ALL=C
  local aur_ver aur_asset="" same=false
  aur_srcinfo_current "$1" || return 1
  aur_ver=$(_plain_value "$1/PKGBUILD" pkgver)
  [[ -z "${4:-}" ]] || aur_asset=$(_plain_value "$1/PKGBUILD" "$4")
  if cmp -s "$1/PKGBUILD" "$2/PKGBUILD" && cmp -s "$1/.SRCINFO" "$2/.SRCINFO"; then
    same=true
  fi
  # Rebuilds of sources that keep the checksums of the AUR hand over its files
  [[ -z "${7:-}" || "$same" == true ]] || return 2
  if [[ "$aur_ver" == "$3" && "$aur_asset" == "${5:-}" && -z "${6:-}" ]]; then
    [[ "$same" == false ]] || return 0
    log_err "The AUR has ${3}${4:+ with $4=${5:-}} already, so the prepared files must be those of the AUR"
    return 1
  fi
  if [[ "$same" == true && -n "${6:-}" ]]; then
    log_err "The prepared files are those of the AUR, without the change of arch=() to $6"
    return 1
  fi
  if [[ "$same" == true ]]; then
    log_err "The prepared files are those of the AUR, which has ${aur_ver}${4:+ with $4=$aur_asset}, not ${3}${4:+ with $4=${5:-}}"
    return 1
  fi
  return 2
}

# Args: $1=AUR PKGBUILD, $2=prepared PKGBUILD, $3=version, $4=pkgrel (default
#       1), $5=asset_var, if any, $6=asset value, $7=arch= line the update
#       writes, if any, $8 and $9=arches whose checksum arrays it drops, adds
# Returns: 0 when the prepared file changes only pkgver, pkgrel, arch=, the checksums
#          and the asset_var line, to the values above, 1 otherwise (reason on stderr)
check_prepared_pkgbuild() {
  local version="$3" rel="${4:-1}" asset_var="${5:-}" asset="${6:-}" want_arch="${7:-}"
  local old_parts new_parts value old_arch new_arch old_skel new_skel text
  local -a assets notes lines
  if ! old_parts=$(_pkgbuild_parts "$1" "$asset_var") || ! new_parts=$(_pkgbuild_parts "$2" "$asset_var"); then
    log_err "Could not read the 'PKGBUILD' to compare"
    return 1
  fi
  if _has_nul "$2"; then
    log_err "Prepared 'PKGBUILD' holds a NUL byte"
    return 1
  fi

  # Code after an array or in a function of the AUR copy can turn dead code into live code
  # once the prepared copy writes the array without it
  _sum_parts_ok "$old_parts" "AUR 'PKGBUILD'" && _sum_parts_ok "$new_parts" "Prepared 'PKGBUILD'" || return 1
  _edit_parts_ok "$old_parts" "AUR 'PKGBUILD'" && _edit_parts_ok "$new_parts" "Prepared 'PKGBUILD'" || return 1
  # updpkgsums writes no comment, so any comment or empty line in an array
  # must be one the AUR copy has, as often as it has it
  output_lines notes _new_notes "$old_parts" "$new_parts" || return 1
  if ((${#notes[@]} > 0)); then
    log_err "Prepared 'PKGBUILD' adds comments or empty lines to the checksum arrays:"
    printf '  %s\n' "${notes[@]@Q}" >&2
    return 1
  fi
  # updpkgsums writes all checksum arrays in one block at the place of the first one, and a run
  # without it leaves them where they stand, but for those of the arches that go and come back
  old_skel=$(_arch_skel "$old_parts" "${8:-}") && new_skel=$(_arch_skel "$new_parts" "${9:-}") || return 1
  if [[ "$old_skel" != "$new_skel" ]]; then
    old_skel=$(_merged_skel all "$old_parts") && new_skel=$(_merged_skel runs "$new_parts") || return 1
    if [[ "$old_skel" != "$new_skel" ]]; then
      log_err "Prepared 'PKGBUILD' changes lines outside 'pkgver', 'pkgrel' and checksums"
      return 1
    fi
  fi
  old_arch=$(grep $'^ARCH\t' <<<"$old_parts" || true)
  new_arch=$(grep $'^ARCH\t' <<<"$new_parts" || true)
  if [[ -z "$want_arch" && "$new_arch" != "$old_arch" ]]; then
    log_err "Prepared 'PKGBUILD' changes lines outside 'pkgver', 'pkgrel' and checksums"
    return 1
  fi
  if [[ -n "$want_arch" && "$new_arch" != "ARCH"$'\t'"${want_arch#arch=}" ]]; then
    log_err "Prepared 'PKGBUILD' has arch=${new_arch#ARCH$'\t'}, expected ${want_arch}"
    return 1
  fi
  old_skel=$(_arch_sum_arrays "$old_parts" "${8:-}" drop) && new_skel=$(_arch_sum_arrays "$new_parts" "${9:-}" drop) || return 1
  if [[ "$old_skel" != "$new_skel" ]]; then
    log_err "Prepared 'PKGBUILD' changes the checksum arrays: their names, lengths or SKIP entries differ from the AUR"
    return 1
  fi
  # Parts lines start with their kind and a tab, so none of them is empty
  text=$(grep $'^PKGVER\t' <<<"$new_parts") || (($? == 1)) || return 1
  text_lines lines "$text"
  for value in "${lines[@]}"; do
    IFS=$'\t' read -r _ value <<<"$value"
    if [[ "$value" != "$version" ]]; then
      log_err "Prepared 'PKGBUILD' has pkgver=${value}, expected ${version}"
      return 1
    fi
  done
  text=$(grep $'^PKGREL\t' <<<"$new_parts") || (($? == 1)) || return 1
  text_lines lines "$text"
  for value in "${lines[@]}"; do
    IFS=$'\t' read -r _ value <<<"$value"
    if [[ "$value" != "$rel" ]]; then
      log_err "Prepared 'PKGBUILD' has pkgrel=${value}, expected ${rel}"
      return 1
    fi
  done
  [[ -n "$asset_var" ]] || return 0
  text=$(grep $'^ASSET\t' <<<"$new_parts") || (($? == 1)) || return 1
  text_lines assets "$text"
  assets=("${assets[@]#ASSET$'\t'}")
  if ((${#assets[@]} != 1)); then
    log_err "Prepared 'PKGBUILD' needs one ${asset_var}= line, it has ${#assets[@]}"
    return 1
  fi
  if [[ "${assets[0]}" != "$asset" ]]; then
    log_err "Prepared 'PKGBUILD' has ${asset_var}=${assets[0]}, expected ${asset}"
    return 1
  fi
}

# Print the value of the one $2= line of PKGBUILD $1, whose messages name the file $3
# Returns: 1 for no such line, several, or a refused value (reason on stderr)
_asset_line_value() {
  local -a values
  output_lines values sed -n "s/^$2=//p" "$1" || return 1
  if ((${#values[@]} != 1)); then
    log_err "$3 needs one '$2=' line, it has ${#values[@]}"
    return 1
  fi
  validate_asset_value "${values[0]}" || return 1
  printf '%s\n' "${values[0]}"
}

# Print the value of the first line of PKGBUILD $1 that sets variable $2, as bash reads
# it: without its quotes and without a comment after it; fails when sed cannot read the file
_plain_value() {
  local value end='([[:space:]]+#.*|[[:space:]]*)$'
  local dq="^\"([^\"]*)\"$end" sq="^'([^']*)'$end" bare="^([^[:space:]]*)$end"
  value=$(sed -n "s/^$2=//p" "$1") || return 1
  value=${value%%$'\n'*}
  if [[ "$value" =~ $dq || "$value" =~ $sq || "$value" =~ $bare ]]; then
    value="${BASH_REMATCH[1]}"
  fi
  printf '%s\n' "$value"
}

# Succeeds for a value of _plain_value without characters that bash takes as quotes,
# operators or expansions, whose text is then the value bash reads
_plain_literal() {
  [[ "$1" != *[\$\`\'\"\\\;\&\|\(\)\<\>~]* ]]
}

# Fails for an update to version $2 at the pkgver of the .SRCINFO of AUR copy $1 when its PKGBUILD
# builds pkgver: the pkgrel rules find the AUR pkgrel only beside a literal pkgver
aur_pkgver_literal() {
  local ver srcinfo_ver
  srcinfo_ver=$(srcinfo_pkgver "$1/.SRCINFO" 2>/dev/null) || srcinfo_ver=""
  [[ "$srcinfo_ver" == "$2" ]] || return 0
  ver=$(_plain_value "$1/PKGBUILD" pkgver) || return 1
  ! _plain_literal "$ver" || return 0
  log_err "The AUR 'PKGBUILD' sets 'pkgver' to $(_shown_line "$ver"), and updates at its version $2 need a literal 'pkgver' to keep the AUR 'pkgrel', see https://aurtomator.dev/supported-packages/#sources-that-do-not-follow-pkgver-blocked"
  return 1
}

# Print the pkgrel of an update of AUR PKGBUILD $1 to version $2: the AUR
# pkgrel when the AUR has that version already, and 1 for a new version
_update_pkgrel() {
  local aur_ver
  aur_ver=$(_plain_value "$1" pkgver) || return 1
  if [[ "$2" == "$aur_ver" ]]; then
    _plain_value "$1" pkgrel
  else
    echo 1
  fi
}

# Print the pkgrel of an update of a package with asset_var: 1 for a new version, the AUR
# pkgrel plus one for a new asset value of its version, the AUR pkgrel for the same value
# Args: $1=AUR PKGBUILD, $2=asset_var, $3=version, $4=asset value
# Returns: 1 for a refused asset_var line, or a rebuild of a pkgrel that is no integer of at most 18 digits
_asset_pkgrel() {
  local -x LC_ALL=C
  local old_asset old_ver old_rel
  old_asset=$(_asset_line_value "$1" "$2" "AUR 'PKGBUILD'") || return 1
  old_ver=$(_plain_value "$1" pkgver) || return 1
  if [[ "$3" != "$old_ver" ]]; then
    echo 1
    return 0
  fi
  old_rel=$(_plain_value "$1" pkgrel) || return 1
  if [[ "$4" == "$old_asset" ]]; then
    printf '%s\n' "$old_rel"
    return 0
  fi
  _rebuild_pkgrel "$1" "$3"
}

# Print the pkgrel of a rebuild of version $2 against AUR PKGBUILD $1: the AUR pkgrel plus one, or 1 for a version
# the AUR lacks; fails for a pkgrel that is no integer of at most 18 digits, since bash arithmetic wraps past 64 bits
_rebuild_pkgrel() {
  local -x LC_ALL=C
  local old_ver old_rel
  old_ver=$(_plain_value "$1" pkgver) || return 1
  if [[ "$2" != "$old_ver" ]]; then
    echo 1
    return 0
  fi
  old_rel=$(_plain_value "$1" pkgrel) || return 1
  if [[ ! "$old_rel" =~ ^[0-9]{1,18}$ ]]; then
    log_err "Rebuilds need an integer 'pkgrel' of at most 18 digits in the AUR 'PKGBUILD', it has ${old_rel}"
    return 1
  fi
  echo "$((10#$old_rel + 1))"
}

# Set variable $1 to the last two characters of text $2, where a percent code is the character it stands for;
# control characters, bytes past ASCII and places before the start of the text count as spaces
_chars_before() {
  local -n chars_before_out=$1
  local chars_before_text="$2" chars_before_char
  chars_before_out=""
  for _ in 1 2; do
    chars_before_char=" "
    if [[ "$chars_before_text" == *%[[:xdigit:]][[:xdigit:]] ]]; then
      [[ "${chars_before_text: -2}" != [2-7]? ]] || printf -v chars_before_char '%b' "\\x${chars_before_text: -2}"
      chars_before_text="${chars_before_text%???}"
    elif [[ -n "$chars_before_text" ]]; then
      chars_before_char="${chars_before_text: -1}"
      chars_before_text="${chars_before_text%?}"
    fi
    chars_before_out="$chars_before_char$chars_before_out"
  done
}

# Set variable $1 to the first two characters of text $2, read as _chars_before reads them
_chars_after() {
  # Spaces stand for the places after the end of the text
  local chars_after_text="$2  " chars_after_len=0
  for _ in 1 2; do
    if [[ "${chars_after_text:chars_after_len}" == %[[:xdigit:]][[:xdigit:]]* ]]; then
      chars_after_len=$((chars_after_len + 3))
    else
      chars_after_len=$((chars_after_len + 1))
    fi
  done
  _chars_before "$1" "${chars_after_text:0:chars_after_len}"
}

# Replace the old version in line $1, also with _ for . and +, as the commit hash after the last +, cut at the first +
# and without its last component while a dot stays: longest first, never in a number or percent code, no hash in a word
# Args: $1=line, $2=old version, $3=new version, $4=old upstream version, $5=new upstream version,
#       $6=arch names, which stay as they are, separated by spaces
_bump_version() {
  local rest="$1" old="$2" new="$3" out="" i matched word kept before after
  local short=-1 hash=-1 hash_re='^g?[0-9a-f]{7,40}$'
  if [[ -z "$old" ]]; then
    printf '%s\n' "$rest"
    return 0
  fi
  local -a olds=("$old") news=("$new") arch_names=() words=()
  read -ra words <<<"${6:-}"
  # Arch names without a letter could equal a version
  for word in "${words[@]}"; do
    [[ "$word" != *[A-Za-z]* ]] || arch_names+=("$word")
  done
  if [[ "$old" == *[.+]* ]]; then
    olds+=("${old//[.+]/_}")
    news+=("${new//[.+]/_}")
  fi
  if [[ "$old" == *+* ]]; then
    if [[ "${old##*+}" =~ $hash_re && "${new##*+}" =~ $hash_re ]]; then
      hash=${#olds[@]}
      olds+=("${old##*+}")
      news+=("${new##*+}")
    fi
    olds+=("${old%%+*}")
    news+=("${new%%+*}")
  fi
  old="${old%%+*}"
  new="${new%%+*}"
  if [[ "${old%.*}" == *.* ]]; then
    short=${#olds[@]}
    olds+=("${old%.*}")
    news+=("${new%.*}")
  fi
  if [[ -n "${4:-}" && -n "${5:-}" ]]; then
    olds+=("$4")
    news+=("$5")
  fi

  while [[ -n "$rest" ]]; do
    # The longest arch name that starts here stays as it is, so x86_64 keeps the 64 of version 64
    kept=""
    for word in "${arch_names[@]}"; do
      if [[ "$rest" == "$word"* ]] && ((${#word} > ${#kept})); then
        kept="$word"
      fi
    done
    if [[ -n "$kept" ]]; then
      out+="$kept"
      rest="${rest:${#kept}}"
      continue
    fi
    # Version 2 is no part of %2F
    if [[ "$rest" == %[[:xdigit:]][[:xdigit:]]* ]]; then
      out+="${rest:0:3}"
      rest="${rest:3}"
      continue
    fi
    matched=false
    for i in "${!olds[@]}"; do
      # Empty forms, as before the + of +1, would match at every position and never move on
      [[ -n "${olds[$i]}" && "$rest" == "${olds[$i]}"* ]] || continue
      _chars_before before "${1:0:${#1}-${#rest}}"
      _chars_after after "${rest:${#olds[$i]}}"
      # Tags put a dot before a hash, as v1.0-dev.ce29402 does; the version without its last
      # component before a dot and a digit is part of another, as in dep-1.2.9
      if ((i == hash)); then
        [[ "$before" != ?[0-9A-Za-z] && "$after" != [0-9A-Za-z]* ]] || continue
      elif [[ "$before" == ?[0-9] || "$after" == [0-9]* ]] || { ((i == short)) && [[ "$after" == .[0-9] ]]; }; then
        continue
      elif [[ "$before" == ?. ]]; then
        # Names can join words and the whole version with dots, as Demo.Reader.1.2.3.AppImage
        # does; demo.1 is a man page
        [[ "$i" == 0 && "${olds[0]}" == *.* && "$before" == [A-Za-z]? ]] || continue
      fi
      out+="${news[$i]}"
      rest="${rest:${#olds[$i]}}"
      matched=true
      break
    done
    if [[ "$matched" == false ]]; then
      out+="${rest:0:1}"
      rest="${rest:1}"
    fi
  done
  printf '%s\n' "$out"
}

# Print line $1 with each dash form of version $2 turned back into $2: the pkgver_dash character
# $3 written as a dash, as ${pkgver//_/-} does, or with drop a dash between two characters
_undash_version() {
  local rest="$1" version="$2" dash="$3" re="" out="" c i match
  for ((i = 0; i < ${#version}; i++)); do
    c="${version:i:1}"
    if [[ "$dash" == drop ]] && ((i > 0)); then
      re+="-?"
    fi
    if [[ "$c" == "$dash" ]]; then
      re+="[$c-]"
    else
      re+="[$c]"
    fi
  done
  # Percent codes match first and stay, so 0-1 is no part of %40-1
  while [[ -n "$re" && "$rest" =~ %[[:xdigit:]][[:xdigit:]]|$re ]]; do
    match="${BASH_REMATCH[0]}"
    out+="${rest%%"$match"*}"
    if [[ "$match" == %* ]]; then
      out+="$match"
    else
      out+="$version"
    fi
    rest="${rest#*"$match"}"
  done
  printf '%s\n' "$out$rest"
}

# Print line $1 with version $2 in the form ${pkgver//<pkgver_dash $4>/-} turned into version $3, arch
# names $5 kept; fails when $1 holds $2 with dashes in any other form, which the check does not derive
_bump_dash_form() {
  local line="$1" old="$2" new="$3" dash="$4" re="^" rest c i match before after
  # Empty versions match an empty string at every pass of the loop below
  if [[ -z "$dash" || -z "$old" || "$old" == "$new" ]]; then
    printf '%s\n' "$line"
    return 0
  fi
  for ((i = 0; i < ${#old}; i++)); do
    c="${old:i:1}"
    if [[ "$dash" == drop ]] && ((i > 0)); then
      re+="-?"
    fi
    if [[ "$c" == "$dash" ]]; then
      re+="[$c-]"
    else
      re+="[$c]"
    fi
  done
  rest="$line"
  while [[ -n "$rest" ]]; do
    if [[ "$rest" == %[[:xdigit:]][[:xdigit:]]* ]]; then
      rest="${rest:3}"
      continue
    fi
    if [[ "$rest" =~ $re ]]; then
      match="${BASH_REMATCH[0]}"
      _chars_before before "${line:0:${#line}-${#rest}}"
      _chars_after after "${rest:${#match}}"
      if [[ "$before" != ?[0-9.] && "$after" != [0-9]* ]]; then
        [[ "$match" == "$old" || ("$dash" != drop && "$match" == "${old//"$dash"/-}") ]] || return 1
        rest="${rest:${#match}}"
        continue
      fi
    fi
    rest="${rest:1}"
  done
  [[ "$dash" == drop ]] || line=$(_bump_version "$line" "${old//"$dash"/-}" "${new//"$dash"/-}" "" "" "${5:-}")
  printf '%s\n' "$line"
}

# Args: $1=AUR line, $2=prepared line, $3=old and $4=new version, $5=pkgver_dash or drop, $6=arch names
# Returns: 0 when the prepared line is the AUR line with the version replaced, a dash in place
#          of the pkgver_dash character counting as that character, or as nothing for drop
_bumped_with_dash() {
  local old new
  new=$(_undash_version "$2" "$4" "$5") && old=$(_undash_version "$1" "$3" "$5") &&
    old=$(_bump_version "$old" "$3" "$4" "" "" "${6:-}") || return 1
  [[ "$new" == "$old" ]]
}

# Set variable $1 to the part of line $2 before the first asset value $3 outside percent codes, as value 2 is no
# part of %2F; fails without such a value. Asset values hold no %, so none of them crosses a masked code
_before_asset() {
  local before_asset_masked="${2//\%[[:xdigit:]][[:xdigit:]]/%%%}"
  [[ "$before_asset_masked" == *"$3"* ]] || return 1
  before_asset_masked="${before_asset_masked%%"$3"*}"
  printf -v "$1" '%s' "${2:0:${#before_asset_masked}}"
}

# Succeeds when prepared line $2 is AUR line $1 with version $3 as $4 and each asset value $8 outside percent codes
# as $9, compared part by part; $5 and $6 are the upstream versions, $7 pkgver_dash or drop, $10 arch names
_bumped_line() {
  local old="$1" new="$2" bumped old_part new_part
  if [[ -n "${8:-}" ]]; then
    while _before_asset old_part "$old" "$8"; do
      if ! _before_asset new_part "$new" "$9" || ! _bumped_line "$old_part" "$new_part" "${@:3:5}" "" "" "${10:-}"; then
        return 1
      fi
      old="${old:${#old_part}+${#8}}"
      new="${new:${#new_part}+${#9}}"
    done
  fi
  bumped=$(_bump_version "$old" "$3" "$4" "$5" "$6" "${10:-}") || return 1
  [[ "$new" == "$bumped" ]] || _bumped_with_dash "$old" "$new" "$3" "$4" "$7" "${10:-}"
}

# Print the arch names of .SRCINFO $1, from its arch lines and the ends of its keys, as
# source_x86_64 ends, separated by spaces
_srcinfo_arch_words() {
  awk -F' = ' '
    { key = $1; sub(/^[ \t]+/, "", key) }
    key == "arch" { words[$2] = 1 }
    key ~ /^[a-z0-9]+_./ { sub(/^[a-z0-9]+_/, "", key); words[key] = 1 }
    END { for (word in words) printf "%s ", word }
  ' "$1"
}

# Print line $1 with pkgrel $4 in each <version $2>-<pkgrel $3> and <version>_<pkgrel> that has
# no digit or dot before it and no digit, or dot and digit, after it
_with_rel() {
  local LC_ALL=C line="$1" rest out find before after joint
  for joint in - _; do
    rest="$line" out="" find="$2$joint$3"
    while [[ "$rest" == *"$find"* ]]; do
      if [[ "$rest" == %[[:xdigit:]][[:xdigit:]]* ]]; then
        out+="${rest:0:3}"
        rest="${rest:3}"
      elif [[ "$rest" == "$find"* ]]; then
        rest="${rest:${#find}}"
        _chars_before before "$out"
        _chars_after after "$rest"
        if [[ "$before" == ?[0-9.] || "$after" == [0-9]* || "$after" == .[0-9] ]]; then
          out+="$find"
        else
          out+="$2$joint$4"
        fi
      else
        out+="${rest:0:1}"
        rest="${rest:1}"
      fi
    done
    line="$out$rest"
  done
  printf '%s\n' "$line"
}

# Succeeds as _bumped_line does, with arch names $13; when the AUR PKGBUILD expands pkgrel ($12=yes),
# each version with AUR pkgrel $10 in line $1 first takes pkgrel $11 of the update, as _with_rel writes it
_bumped_any_rel() {
  local line
  if [[ "${12:-}" == yes && -n "${10}" && "${10}" != "${11}" ]]; then
    line=$(_with_rel "$1" "$3" "${10}" "${11}") || return 1
    _bumped_line "$line" "${@:2:8}" "${13:-}"
  else
    _bumped_line "${@:1:9}" "${13:-}"
  fi
}

# Print line $1 with each percent code as the character it stands for, read as _chars_before reads it
_percent_decoded() {
  local LC_ALL=C text="" rest="$1" code char
  while [[ "$rest" =~ %[[:xdigit:]][[:xdigit:]] ]]; do
    code="${BASH_REMATCH[0]}"
    _chars_before char "$code"
    text+="${rest%%"$code"*}${char: -1}"
    rest="${rest#*"$code"}"
  done
  printf '%s\n' "$text$rest"
}

# Succeeds when line $1 holds a commit id of 40 digits at most that starts with the hash of old version $2,
# as 1.0+g<hash>, r5.<hash> or 1.0.r5.g<hash> end in one, while new version $3 ends in that of another commit
_holds_old_commit() {
  local LC_ALL=C old new text re='(\+|(^|\.)r[0-9]+\.)g?([0-9a-f]{7,40})$'
  [[ "$2" =~ $re ]] || return 1
  old="${BASH_REMATCH[3]}"
  [[ "$3" =~ $re ]] || return 1
  new="${BASH_REMATCH[3]}"
  [[ "$old" != "$new"* && "$new" != "$old"* ]] || return 1
  # The id in %40abc1234 follows @, not the digit 0
  text=$(_percent_decoded "$1")
  re="(^|[^0-9A-Za-z])g?${old}[0-9a-f]{0,$((40 - ${#old}))}([^0-9A-Za-z]|\$)"
  [[ "$text" =~ $re ]]
}

# Succeeds when line $1 holds the commit of old version $2 or a form of it that the check of a line moves to version
# $3: $4 and $5 are the upstream versions, $6 pkgver_dash or drop, $7 and $8 the old and new asset value, $9 arch names
_moves_version() {
  local text line bumped
  local -a texts=("$1")
  # The % of ${file%24.04} and of sed s%24.04%x% starts no code, and 28%2B22 holds version 28+22
  [[ "$1" != *%[[:xdigit:]][[:xdigit:]]* ]] || texts+=("${1//\%/ }" "$(_percent_decoded "$1")")
  for text in "${texts[@]}"; do
    line="$text"
    [[ -z "$6" ]] || line=$(_undash_version "$line" "$2" "$6")
    if [[ "$line" == *"${2:0:1}"* || "$line" == *"${2##*+}"* || (-n "$4" && "$line" == *"${4:0:1}"*) ]]; then
      bumped=$(_bump_version "$line" "$2" "$3" "$4" "$5" "$9")
      [[ "$bumped" == "$line" ]] || return 0
    fi
    ! _holds_old_commit "$text" "$2" "$3" || return 0
  done
  [[ -n "$7" && "$7" != "$8" ]] || return 1
  # Codes hold two digits, so longer values count anywhere, as 120-1 in ${file%120-1} and ${file%b120-1}
  ((${#7} < 3)) || [[ "$1" != *"$7"* ]] || return 0
  _before_asset line "$1" "$7" || _before_asset line "${texts[-1]}" "$7"
}

# Print line $1 without each copy of value $2 that stands whole: after the start, a quote, a blank, ( or =,
# and before the end, a quote, a blank or )
_drop_whole() {
  local rest="$1" out="" before left='^$|['\''"[:blank:](=]$' right='^$|^['\''"[:blank:])]'
  while [[ "$rest" == *"$2"* ]]; do
    before=${rest%%"$2"*}
    rest=${rest:${#before}+${#2}}
    if [[ "$before" =~ $left && "$rest" =~ $right ]]; then
      out+=$before
    else
      out+=$before$2
    fi
  done
  printf '%s' "$out$rest"
}

# Print the first line of PKGBUILD text $1 where _moves_version, with $4 to $10 as its $3 to $9, finds old version $3,
# once the values of AUR .SRCINFO $2 where it finds it, but pkgver, pkgrel and sources, leave it, or nothing
_held_version_line() {
  local line rest value text
  local -a all values=()
  text=$(awk -F' = ' '
      { key = $1; sub(/^[ \t]+/, "", key) }
      NF > 1 && key != "pkgver" && key != "pkgrel" && key !~ /^source(_|$)/ {
        value = substr($0, index($0, " = ") + 3); print length(value) "\t" value
      }
    ' "$2" | LC_ALL=C sort -rn | cut -f2-) || return 1
  # Empty values sort last, and _moves_version finds no version in them
  text_lines all "$text"
  for value in "${all[@]}"; do
    ! _moves_version "$value" "${@:3}" || values+=("$value")
  done
  while IFS= read -r line; do
    rest="$line"
    for value in "${values[@]}"; do
      [[ "$rest" != *"$value"* ]] || rest=$(_drop_whole "$rest" "$value")
    done
    if _moves_version "$rest" "${@:3}"; then
      printf '%s\n' "$line"
      return 0
    fi
  done <<<"$1"
}

# Print "SKIP <arch suffix>:<index>" for each source of .SRCINFO $1 that is SKIP in every
# checksum array of its arch suffix, and "HASH <arch suffix>:<index>" for every other one
_source_checksums() {
  awk -F' = ' '
    { key = $1; sub(/^[ \t]+/, "", key) }
    key ~ /^(ck|md5|sha1|sha224|sha256|sha384|sha512|b2)sums(_[A-Za-z0-9_]+)?$/ {
      entry = substr(key, index(key, "sums") + 4) ":" count[key]++
      listed[entry] = 1
      if ($2 != "SKIP") hashed[entry] = 1
    }
    END { for (entry in listed) print (entry in hashed ? "HASH " : "SKIP ") entry }
  ' "$1"
}

# Succeeds when makepkg downloads source entry $1 over http, https or ftp
_is_download() {
  local url="${1#*::}"
  [[ "$1" == *://* && "${url%%://*}" =~ ^(http|https|ftp)$ ]]
}

# Succeeds when makepkg checks out source entry $1 with a VCS client at a fixed commit, tag or revision
_is_vcs_pin() {
  local url="${1#*::}"
  [[ "$1" == *://* && "${url%%://*}" =~ ^(bzr|fossil|git|hg|svn)(\+.+)?$ && "$url" == *#* ]] || return 1
  local fragment="${url#*#}"
  [[ "${fragment%%=*}" =~ ^(commit|tag|revision)$ ]]
}

# Succeeds when source lines $1 and $2 save their file under names before :: that differ in
# digits alone, with the same URL after it
_name_differs_in_digits() {
  local old new
  [[ "$1" == *::* && "$2" == *::* && "${1#*::}" == "${2#*::}" ]] || return 1
  old=$(sed -E 's/[0-9]+/0/g' <<<"${1%%::*}") && new=$(sed -E 's/[0-9]+/0/g' <<<"${2%%::*}") || return 1
  [[ "$old" == "$new" ]]
}

# Print line $1 of a .SRCINFO for a message without its indent, in the quoting of ${line@Q}
# when it holds a control character, which a terminal or a log would act on
_shown_line() {
  local line
  [[ "$1" =~ ^[[:space:]]* ]]
  line=${1:${#BASH_REMATCH[0]}}
  if has_control "$line"; then
    printf '%s' "${line@Q}"
  else
    printf '%s' "$line"
  fi
}

# Drop the empty lines at the end of array $1: makepkg --printsrcinfo writes none, and some
# AUR copies end in one, as those of mksrcinfo v8 do
_drop_trailing_blank() {
  local -n lines_ref="$1"
  while ((${#lines_ref[@]} > 0)) && [[ -z "${lines_ref[-1]}" ]]; do
    unset 'lines_ref[-1]'
  done
}

# Check prepared .SRCINFO $3 against AUR .SRCINFO $2 line by line, as step 5 of publish in
# https://aurtomator.dev/internals/update-process/#prepare-and-publish describes
# Args: $1=text of the AUR PKGBUILD, as _pkgbuild_text prints it, $2=AUR .SRCINFO,
#       $3=prepared .SRCINFO, $4=version, $5=pkgver_dash or drop, $6=pkgver_format,
#       $7=pkgrel (default 1), $8 and $9=old and new asset value, $10 and $11=arches
#       whose lines leave both copies first
# Returns: 0 when every line follows, 1 otherwise (reason on stderr)
check_prepared_srcinfo() {
  local text="$1"
  shift
  local version="$3" dash="${4:-}" format="${5:-}" rel="${6:-1}" old_asset="${7:-}" new_asset="${8:-}"
  if [[ ! -r "$1" || ! -r "$2" ]]; then
    log_err "Could not read the '.SRCINFO' to compare"
    return 1
  fi
  if _has_nul "$2"; then
    log_err "Prepared '.SRCINFO' holds a NUL byte"
    return 1
  fi
  local -a old_lines new_lines
  output_lines old_lines _srcinfo_without "$1" "${9:-}" "$2" || return 1
  output_lines new_lines _srcinfo_without "$2" "${10:-}" "$1" || return 1
  _drop_trailing_blank old_lines
  _drop_trailing_blank new_lines
  if [[ "${#old_lines[@]}" -ne "${#new_lines[@]}" ]]; then
    log_err "Prepared '.SRCINFO' adds or removes lines"
    return 1
  fi

  local old_ver old_rel old_up="" new_up="" expands=no rel_re='[$]([{]pkgrel[^A-Za-z0-9_]|pkgrel([^A-Za-z0-9_]|$))'
  old_ver=$(srcinfo_value "$1" pkgver)
  aur_pkgver_ok "$old_ver" || return 1
  old_rel=$(srcinfo_value "$1" pkgrel)
  if [[ -n "$old_rel" && ! "$old_rel" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
    log_err "The AUR '.SRCINFO' has pkgrel = $(_shown_line "$old_rel"), which 'makepkg' does not write"
    return 1
  fi
  # Lines hold the pkgrel of the update only where the PKGBUILD expands pkgrel
  [[ ! "$text" =~ $rel_re ]] || expands=yes
  if [[ -n "$format" ]]; then
    old_up=$(_unformat_version "$old_ver" "$format")
    new_up=$(_unformat_version "$version" "$format")
  fi
  local arch_words held
  arch_words="$(_srcinfo_arch_words "$1") ${9:-} ${10:-}"
  held=$(_held_version_line "$text" "$1" "$old_ver" "$version" "$old_up" "$new_up" "$dash" "$old_asset" "$new_asset" "$arch_words") || return 1
  if [[ -n "$held" ]]; then
    log_err "The AUR 'PKGBUILD' holds the old version in a line the update keeps: $(_shown_line "$held"). The update writes only 'pkgver=', 'pkgrel=', the asset line and the checksums, see https://aurtomator.dev/supported-packages/#sources-that-do-not-follow-pkgver-blocked"
    return 1
  fi

  local -A skip_sources=() hashed_sources=() source_counts=()
  local checksum entry checksums sum_line
  local -a sum_lines
  checksums=$(_source_checksums "$1") || return 1
  text_lines sum_lines "$checksums"
  for sum_line in "${sum_lines[@]}"; do
    read -r checksum entry <<<"$sum_line"
    if [[ "$checksum" == SKIP ]]; then
      skip_sources["$entry"]=1
    else
      hashed_sources["$entry"]=1
    fi
  done

  # Groups are the common sources and checksums, _, or those of one
  # architecture, _x86_64
  local -A arch_groups=() arches=() pinned_in=() vcs_in=() changed_in=() sum_counts=() sum_moved=() renamed=()
  local i old new moved key old_key new_key kind old_val new_val old_name new_name old_url new_url n expected group arch has_arch=false changed=false in_pkgbase=true arch_changed=false
  for i in "${!new_lines[@]}"; do
    old="${old_lines[$i]}"
    new="${new_lines[$i]}"
    split_first "$new" " = " new_key new_val
    split_first "$old" " = " old_key old_val
    [[ "$new_key" =~ ^[[:space:]]* ]]
    key=${new_key:${#BASH_REMATCH[0]}}
    if [[ "$key" == "pkgver" || "$key" == "pkgrel" ]]; then
      kind="$key"
    elif [[ "$key" =~ ^(ck|md5|sha1|sha224|sha256|sha384|sha512|b2)sums(_[A-Za-z0-9_]+)?$ ]]; then
      kind=sums
    elif [[ "$key" =~ ^source(_[A-Za-z0-9_]+)?$ ]]; then
      kind=source
    else
      kind=other
    fi
    if [[ "$kind" != "other" && "$old_key" != "$new_key" ]]; then
      log_err "Prepared '.SRCINFO' line $((i + 1)) has another key than the AUR copy: $(_shown_line "$new")"
      return 1
    fi
    # Expected lines take the new pkgrel where _bumped_any_rel does
    moved="$old"
    if [[ "$expands" == yes && -n "$old_rel" && "$old_rel" != "$rel" ]]; then
      moved=$(_with_rel "$old" "$old_ver" "$old_rel" "$rel") || return 1
    fi
    case "$kind" in
      pkgver)
        [[ "$new_val" == "$version" ]] || {
          log_err "Prepared '.SRCINFO' has pkgver = $(_shown_line "$new_val"), expected ${version}"
          return 1
        }
        ;;
      pkgrel)
        [[ "$new_val" == "$rel" ]] || {
          log_err "Prepared '.SRCINFO' has pkgrel = $(_shown_line "$new_val"), expected ${rel}"
          return 1
        }
        ;;
      sums)
        if [[ ! "$new_val" =~ ^([0-9a-fA-F]+|SKIP)$ ]] ||
          [[ "$new_val" == "SKIP" && "$old_val" != "SKIP" ]] ||
          [[ "$new_val" != "SKIP" && "$old_val" == "SKIP" ]]; then
          log_err "Prepared '.SRCINFO' line $((i + 1)) is not a checksum matching the AUR copy: $(_shown_line "$new")"
          return 1
        fi
        group="${key#*sums}"
        group="${group:-_}"
        arch_groups["$group"]=1
        n="${sum_counts[$key]:-0}"
        sum_counts[$key]=$((n + 1))
        if [[ "$new" != "$old" ]]; then
          changed=true
          changed_in["$group"]=1
          sum_moved["${key#*sums}:$n"]=1
        fi
        ;;
      source)
        n="${source_counts[$key]:-0}"
        source_counts[$key]=$((n + 1))
        expected=$(_bump_version "$old" "$old_ver" "$version" "$old_up" "$new_up" "$arch_words")
        if [[ "$text" == *"$old_val"* ]]; then
          if [[ "$new" != "$old" ]]; then
            log_err "Prepared '.SRCINFO' line $((i + 1)) changes a value the 'PKGBUILD' holds as text: $(_shown_line "$new"), expected $(_shown_line "$old")"
            return 1
          fi
        elif ! _bumped_any_rel "$old" "$new" "$old_ver" "$version" "$old_up" "$new_up" "$dash" "$old_asset" "$new_asset" "$old_rel" "$rel" "$expands" "$arch_words" &&
          ! { [[ -n "${skip_sources["${key#source}:$n"]:-}" ]] &&
            _name_differs_in_digits "$expected" "$new"; }; then
          expected=$(_bump_version "$moved" "$old_ver" "$version" "$old_up" "$new_up" "$arch_words")
          log_err "Prepared '.SRCINFO' line $((i + 1)) is not the AUR source with the new version: $(_shown_line "$new"), expected $(_shown_line "$expected"). $UNDERIVED_PART"
          return 1
        fi
        group="${key#source}"
        group="${group:-_}"
        arch_groups["$group"]=1
        split_first "$new_val" :: new_name new_url
        split_first "$old_val" :: old_name old_url
        if [[ "$new_url" != "$old_url" ]]; then
          changed=true
          changed_in["$group"]=1
        elif [[ "$new_name" != "$old_name" && -n "${hashed_sources["${key#source}:$n"]:-}" ]] &&
          _is_download "$old_val"; then
          renamed["${key#source}:$n"]="line $((i + 1)) saves the download of the old version under a new name: $(_shown_line "$new_val")"
        fi
        if { [[ -n "${hashed_sources["${key#source}:$n"]:-}" ]] && _is_download "$old_val"; } ||
          _is_vcs_pin "$old_val"; then
          pinned_in["$group"]=1
        fi
        ! _is_vcs_pin "$old_val" || vcs_in["$group"]=1
        ;;
      *)
        [[ "$key" != pkgname ]] || in_pkgbase=false
        if [[ "$key" == arch && "$in_pkgbase" != false ]]; then
          if [[ -z "$new_val" ]]; then
            log_err "Prepared '.SRCINFO' line $((i + 1)) names no arch: $(_shown_line "$new")"
            return 1
          fi
          arches["$new_val"]=1
        fi
        if [[ "$text" == *"$old_val"* ]]; then
          if [[ "$new" != "$old" ]]; then
            log_err "Prepared '.SRCINFO' line $((i + 1)) changes a value the 'PKGBUILD' holds as text: $(_shown_line "$new"), expected $(_shown_line "$old")"
            return 1
          fi
        elif ! _bumped_any_rel "$old" "$new" "$old_ver" "$version" "$old_up" "$new_up" "$dash" "$old_asset" "$new_asset" "$old_rel" "$rel" "$expands" "$arch_words"; then
          expected=$(_bump_version "$moved" "$old_ver" "$version" "$old_up" "$new_up" "$arch_words")
          log_err "Prepared '.SRCINFO' line $((i + 1)) does not follow the version as the 'PKGBUILD' does: $(_shown_line "$new"), expected $(_shown_line "$expected"). $UNDERIVED_PART"
          return 1
        fi
        ;;
    esac
  done
  for group in "${!arch_groups[@]}"; do
    [[ "$group" == _ ]] || has_arch=true
  done
  if [[ "$version" != "$old_ver" && "$has_arch" == false ]]; then
    if [[ -n "${pinned_in[_]:-}" && -z "${changed_in[_]:-}" ]]; then
      log_err "Prepared '.SRCINFO' changes no source URL and no checksum, so the new version would hold the files of the old one"
      return 1
    fi
  elif [[ "$version" != "$old_ver" ]]; then
    # Every arch builds the commit of a common VCS pin, whatever its own downloads do
    if [[ -n "${vcs_in[_]:-}" && -z "${changed_in[_]:-}" ]]; then
      log_err "Prepared '.SRCINFO' changes no common source URL and no common checksum beside a VCS pin, so the new version would hold the files of the old one"
      return 1
    fi
    # The arch lines of pkgbase name an architecture that builds from the common sources
    # alone, and the AUR copy can list one with sources of its own elsewhere or nowhere
    for group in "${!arch_groups[@]}"; do
      [[ "$group" == _ ]] || arches["${group#_}"]=1
    done
    # Once the sources of one arch change with the version, an arch with downloads of its own
    # builds the version from them, and a change of the common sources no longer counts for it
    for group in "${!changed_in[@]}"; do
      [[ "$group" == _ ]] || arch_changed=true
    done
    for arch in "${!arches[@]}"; do
      if [[ "$arch_changed" == true && -n "${pinned_in[_$arch]:-}" ]]; then
        [[ -z "${changed_in[_$arch]:-}" ]] || continue
      elif [[ -z "${pinned_in[_]:-}${pinned_in[_$arch]:-}" || -n "${changed_in[_]:-}${changed_in[_$arch]:-}" ]]; then
        continue
      fi
      log_err "Prepared '.SRCINFO' changes no source URL and no checksum for $arch, so the new version would hold the files of the old one"
      return 1
    done
  fi
  if [[ "$changed" == false && "$new_asset" != "$old_asset" ]]; then
    log_err "Prepared '.SRCINFO' changes no source URL and no checksum, so the new asset value reaches no source"
    return 1
  fi
  for key in "${!renamed[@]}"; do
    if [[ -z "${sum_moved[$key]:-}" ]]; then
      log_err "Prepared '.SRCINFO' ${renamed[$key]}"
      return 1
    fi
  done
  return 0
}

# Check the layout of prepared directory $1 and print its base, the AUR commit the update was
# prepared from; a failure gives the reason on stderr
prepared_base() {
  local f base
  if [[ -L "$1" || ! -d "$1" ]]; then
    log_err "Prepared directory is missing or a symlink: $1"
    return 1
  fi
  for f in PKGBUILD .SRCINFO base; do
    if [[ ! -f "$1/$f" || -L "$1/$f" ]]; then
      log_err "Prepared $f is missing or not a regular file"
      return 1
    fi
  done
  base=$(<"$1/base")
  if [[ ! "$base" =~ ^[0-9a-f]{40}$ ]]; then
    log_err "Prepared base is not a commit id"
    return 1
  fi
  echo "$base"
}

# Succeeds when the head of AUR clone $1 holds the prepared files of $2 as an earlier attempt pushes
# them, byte for byte; with directory $3, each key merged there with its head copy, as key-<name>
head_holds_prepared() {
  local file head_blob prepared_blob name entry mode type
  for file in PKGBUILD .SRCINFO; do
    head_blob=$(git -C "$1" rev-parse --verify --quiet "HEAD:$file") || return 1
    prepared_blob=$(git -C "$1" hash-object --stdin --no-filters <"$2/$file") || return 1
    [[ "$head_blob" == "$prepared_blob" ]] || return 1
  done
  [[ ! -L "$2/keys" && ! -L "$2/keys/pgp" ]] || return 1
  for file in "$2/keys/pgp"/*; do
    [[ -e "$file" || -L "$file" ]] || continue
    name=${file##*/}
    [[ ! -L "$file" && -f "$file" && "$name" =~ ^${PGP_FPR_RE}\.asc$ ]] || return 1
    entry=$(git -C "$1" ls-tree HEAD -- "keys/pgp/$name") || return 1
    read -r mode type head_blob _ <<<"$entry"
    [[ "$mode" == 100* && "$type" == blob ]] || return 1
    if [[ -n "${3:-}" ]]; then
      mkdir -p -- "$3" || return 1
      git -C "$1" cat-file blob "$head_blob" >"$3/head-$name" || return 1
      pgp_publish_key "$3/pgp" "${name%.asc}" "$file" "$3/head-$name" >"$3/key-$name" || return 1
      file="$3/key-$name"
    fi
    prepared_blob=$(git -C "$1" hash-object --stdin --no-filters <"$file") || return 1
    [[ "$head_blob" == "$prepared_blob" ]] || return 1
  done
}

# Print the tree that a push of prepared directory $2 commits on commit $3 of AUR clone $1: the tree of
# $3 with the prepared PKGBUILD, .SRCINFO and key files in it byte for byte, past the attributes of the repo
prepared_tree() {
  local file blob key_files
  local -x GIT_INDEX_FILE
  GIT_INDEX_FILE="$(git -C "$1" rev-parse --absolute-git-dir)/prepared-index" || return 1
  git -C "$1" read-tree "$3" || return 1
  for file in PKGBUILD .SRCINFO; do
    blob=$(git -C "$1" hash-object -w --stdin --no-filters <"$2/$file") || return 1
    git -C "$1" update-index --add --cacheinfo "100644,${blob},${file}" || return 1
  done
  key_files=$(prepared_key_files "$2") || return 1
  while IFS= read -r file; do
    [[ -n "$file" ]] || continue
    blob=$(git -C "$1" hash-object -w --stdin --no-filters <"$file") || return 1
    git -C "$1" update-index --add --cacheinfo "100644,${blob},keys/pgp/${file##*/}" || return 1
  done <<<"$key_files"
  git -C "$1" write-tree
}

# Print the key files of keys/pgp/ in prepared directory $1, one a line, each a regular file named
# by a fingerprint of validpgpkeys of the prepared .SRCINFO
prepared_key_files() {
  local file name
  local -a listed_keys
  if [[ -L "$1/keys" || -L "$1/keys/pgp" ]]; then
    log_err "The prepared keys/ or keys/pgp/ is a link"
    return 1
  fi
  output_lines listed_keys sed -n 's/^[[:space:]]*validpgpkeys = //p' "$1/.SRCINFO" || return 1
  for file in "$1/keys/pgp"/*; do
    [[ -e "$file" || -L "$file" ]] || continue
    name=${file##*/}
    if [[ -L "$file" || ! -f "$file" || ! "$name" =~ ^${PGP_FPR_RE}\.asc$ ]]; then
      log_err "The prepared keys/pgp/$name is no regular file named by a fingerprint of 40 or 64 uppercase hex digits"
      return 1
    fi
    if [[ " ${listed_keys[*]} " != *" ${name%.asc} "* ]]; then
      log_err "The prepared keys/pgp/$name is no key of validpgpkeys"
      return 1
    fi
    printf '%s\n' "$file"
  done
}

# Write to directory $3 key-<name> for each key file of prepared directory $2, its merge with the
# copy in the head of AUR clone $1 in keyring $3/pgp; fails unless each file holds its key alone
prepared_keys() {
  local files file name aur_copy
  files=$(prepared_key_files "$2") || return 1
  while IFS= read -r file; do
    [[ -n "$file" ]] || continue
    name=${file##*/}
    aur_copy=""
    if pgp_aur_copy "$1" "${name%.asc}" "$3/aur-$name"; then
      aur_copy="$3/aur-$name"
    fi
    if ! pgp_publish_key "$3/pgp" "${name%.asc}" "$file" "$aur_copy" >"$3/key-$name"; then
      log_err "The prepared keys/pgp/$name is not the key ${name%.asc} alone"
      return 1
    fi
  done <<<"$files"
}

# Check the prepared PKGBUILD and .SRCINFO against the AUR repo at their base; the old asset
# value and pkgrel come from the AUR PKGBUILD, see _asset_pkgrel
# Args: $1=AUR repo, $2=prepared dir, $3=version, $4=pkgver_dash character
#       or drop, $5=pkgver_format, $6=asset_var, $7=asset value, each if any,
#       $8=arch words of an update that changes arch=(), $9=directory of the
#       commits of the arches that come back, see arch_refs, $10=non-empty
#       for a rebuild of an accepted moved source
# Returns: 0 when both files pass, 1 otherwise (reason on stderr)
check_prepared_files() {
  # Under a UTF-8 locale grep leaves out a line with a byte that is no UTF-8
  local -x LC_ALL=C
  local f rel old_asset="" old_arch want_arch="" drop="" back="" text
  local -a aur_words=() new_words=()
  # git keeps symlinks, and cp writes through one
  for f in PKGBUILD .SRCINFO; do
    if [[ -L "$1/$f" || ! -f "$1/$f" ]]; then
      log_err "$f in the AUR repo is missing, a symlink or not a regular file"
      return 1
    fi
  done
  rel=$(_update_pkgrel "$1/PKGBUILD" "$3") || return 1
  if [[ -n "${6:-}" ]]; then
    rel=$(_asset_pkgrel "$1/PKGBUILD" "$6" "$3" "$7") || return 1
    old_asset=$(_asset_line_value "$1/PKGBUILD" "$6" "AUR 'PKGBUILD'") || return 1
  fi
  if [[ -n "${10:-}" ]]; then
    rel=$(_rebuild_pkgrel "$1/PKGBUILD" "$3") || return 1
  fi
  # The arches the update takes out and those it puts back
  if [[ -n "${8:-}" ]]; then
    output_lines aur_words pkgbuild_arch_words "$1/PKGBUILD" || return 1
    read -ra new_words <<<"$8"
    if ! old_arch=$(grep -m1 '^arch=(' "$1/PKGBUILD"); then
      log_err "The AUR 'PKGBUILD' has no 'arch=(...)' line that could be read"
      return 1
    fi
    want_arch=$(arch_line "$old_arch" "${new_words[@]}") || return 1
    drop=$(arch_minus "${aur_words[*]}" "$8")
    back=$(arch_minus "$8" "${aur_words[*]}")
  fi
  check_prepared_pkgbuild "$1/PKGBUILD" "$2/PKGBUILD" "$3" "$rel" "${6:-}" "${7:-}" "$want_arch" "$drop" "$back" &&
    check_arches_back "${9:-}" "$2" "$back" "$3" "${4:-}" "${5:-}" "${6:-}" "${7:-}" &&
    text=$(_pkgbuild_text "$1/PKGBUILD" "${6:-}") || return 1
  check_prepared_srcinfo "$text" "$1/.SRCINFO" "$2/.SRCINFO" "$3" "${4:-}" "${5:-}" "$rel" "$old_asset" "${7:-}" "$drop" "$back"
}
