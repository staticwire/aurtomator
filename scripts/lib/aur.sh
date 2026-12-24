#!/usr/bin/env bash
#
# aur.sh - Clone, export and push of the AUR git repo of a package
#
# Sourced by lib.sh, after common.sh; setup.sh sources it alone, so aur_ssh_key calls no function of common.sh.

# Set AUR_SSH_KEY_PATH to the path of key $1 for ssh -i, and AUR_SSH_LINK_DIR to the directory of its link, which the caller removes
# ssh expands % and $ in the path of -i, so such a path goes through a link under /tmp; fails on ~ with % or $
aur_ssh_key() {
  local key="$1"
  AUR_SSH_KEY_PATH="$key"
  AUR_SSH_LINK_DIR=""
  [[ -n "$key" ]] || return 0
  [[ "$key" == /* || "$key" == \~* ]] || key="$PWD/$key"
  if [[ "$key" == *[%$]* ]]; then
    [[ "$key" != \~* ]] || return 1
    AUR_SSH_LINK_DIR=$(mktemp -d -p /tmp) || return 1
    ln -s -- "$key" "$AUR_SSH_LINK_DIR/aur-ssh-key" || return 1
    key="$AUR_SSH_LINK_DIR/aur-ssh-key"
  fi
  AUR_SSH_KEY_PATH="$key"
}

# Export GIT_SSH_COMMAND for AUR_SSH_KEY unless the user sets one; the caller removes AUR_SSH_LINK_DIR
# git runs the command through sh, so the path goes in single quotes
aur_git_ssh() {
  AUR_SSH_LINK_DIR=""
  [[ -n "${AUR_SSH_KEY:-}" && -z "${GIT_SSH_COMMAND:-}" ]] || return 0
  if ! aur_ssh_key "$AUR_SSH_KEY"; then
    log_err "'AUR_SSH_KEY' starts with ~ and holds % or \$: set its absolute path, see https://aurtomator.dev/setup/#configuration-file"
    return 1
  fi
  # The limits of git for a stall hold over https alone, and ssh by default waits for a silent server without end
  # ssh offers an agent key that ssh_config names before the key of -i, and an open shared connection takes no key
  export GIT_SSH_COMMAND="ssh -i '${AUR_SSH_KEY_PATH//"'"/"'\\''"}' -o IdentitiesOnly=yes -o IdentityAgent=none -o ControlPath=none -o ConnectTimeout=30 -o ServerAliveInterval=15"
}

# Print URL $1 of a git repo, or for an AUR repo over ssh the https URL of the same repo, since
# host memory names the hosts of https URLs alone
aur_request_url() {
  if [[ "$1" == ssh://aur@aur.archlinux.org/* ]]; then
    printf 'https://aur.archlinux.org/%s\n' "${1#ssh://aur@aur.archlinux.org/}"
  else
    printf '%s\n' "$1"
  fi
}

# Set HTTPS_REMOTE and HTTPS_OPTIONS for AUR URL $1 as https_remote does when an insteadOf of the user sends it to
# ssh, where a public read would need a login. Other rewrites stay, and so does an ssh URL.
aur_https_remote() {
  local url
  HTTPS_REMOTE=$1 HTTPS_OPTIONS=()
  [[ "$1" == https://* ]] || return 0
  url=$(git ls-remote --get-url "$1" 2>/dev/null) || return 0
  # An address with no scheme that is no path is host:path of ssh
  if [[ "$url" =~ ^(git\+)?ssh(\+git)?:// || ("$url" != *://* && "$url" == *:* && "$url" != /*) ]]; then
    https_remote "$1"
  fi
}

# Clone AUR repo $1 into $2 with options $3... of git clone, in 3 attempts AURTOMATOR_RETRY_DELAY
# seconds apart. The variables that end a stall win over the http section of the user.
aur_clone() {
  local attempt delay event request_url
  # No hook of the git config of the user runs in the clone, whatever form sets it, and their template
  # stays out: writes to .git would go through its links
  local -a no_hooks=(--config core.hooksPath=/dev/null)
  for event in post-checkout pre-commit prepare-commit-msg commit-msg post-commit post-rewrite pre-push \
    reference-transaction post-index-change pre-auto-gc; do
    no_hooks+=(--config "hook.$event.enabled=false")
  done
  delay=$(env_seconds AURTOMATOR_RETRY_DELAY 5) || return 1
  request_url=$(aur_request_url "$1") || return 1
  aur_https_remote "$1"
  git_request_begin "$request_url" || return 1
  for attempt in 1 2 3; do
    if GIT_TERMINAL_PROMPT=0 GIT_ASKPASS='' GIT_HTTP_LOW_SPEED_LIMIT=102400 GIT_HTTP_LOW_SPEED_TIME=60 \
      git -c credential.helper= "${HTTPS_OPTIONS[@]}" clone -q --template= --origin origin "${no_hooks[@]}" "${@:3}" \
      "$HTTPS_REMOTE" "$2"; then
      request_end
      # The name that stands for the URL means nothing to git without the options
      ((${#HTTPS_OPTIONS[@]} == 0)) || git -C "$2" remote set-url origin "$1" || return 1
      return 0
    fi
    if [[ "$attempt" -eq 3 ]]; then
      request_end 1
      log_err "Failed to clone AUR repo $1 after 3 attempts"
      return 1
    fi
    log_warn "Clone attempt $attempt failed, retrying in ${delay}s..."
    rm -rf "$2"
    sleep "$delay"
  done
}

# Print the commit of master of the AUR repo of package $1, which the clone of verify-pkg.sh has as HEAD.
# Stalls of a minute end the request, as they end a listing of tags.
aur_head() {
  local rc=0 refs url="https://aur.archlinux.org/$1.git" re=$'^([0-9a-f]{40})\trefs/heads/master$'
  aur_https_remote "$url"
  git_request_begin "$url" || return 1
  refs=$(GIT_TERMINAL_PROMPT=0 GIT_ASKPASS='' GIT_HTTP_LOW_SPEED_LIMIT=102400 GIT_HTTP_LOW_SPEED_TIME=60 \
    git -c credential.helper= "${HTTPS_OPTIONS[@]}" ls-remote "$HTTPS_REMOTE" refs/heads/master) || rc=$?
  request_end "$rc"
  ((rc == 0)) && [[ "$refs" =~ $re ]] || return 1
  printf '%s\n' "${BASH_REMATCH[1]}"
}

# Put the clone back on origin/master when it lands on a detached HEAD, which the AUR can serve
# after two pushes at once, since the AUR refuses a push that is no fast-forward of master
# Args: $1=clone directory, $2=--no-checkout for a clone made without one
aur_reanchor() {
  if ! git -C "$1" symbolic-ref -q HEAD >/dev/null; then
    log_warn "Detached HEAD after clone (remote HEAD != refs/heads/master)"
    log_info "Re-basing on origin/master to allow fast-forward push"
    if [[ "${2:-}" == "--no-checkout" ]]; then
      git -C "$1" branch -f master origin/master &&
        git -C "$1" symbolic-ref HEAD refs/heads/master
    else
      git -C "$1" checkout -B master origin/master
    fi
  fi
}

# Write the top-level entries of HEAD of --no-checkout clone $1 to new directory $2 without git
# filters: a file with its content, a symlink as a link to nowhere, anything else as an empty dir
aur_export() {
  local entry name mode sha
  local -a entries
  mkdir "$2" || return 1
  nul_fields entries git -C "$1" ls-tree -z HEAD || return 1
  for entry in "${entries[@]}"; do
    name="${entry#*$'\t'}"
    [[ -n "$name" && "$name" != */* && "$name" != . && "$name" != .. ]] || continue
    read -r mode _ sha <<<"${entry%%$'\t'*}"
    case "$mode" in
      100*) git -C "$1" cat-file blob "$sha" >"$2/$name" || return 1 ;;
      120000) ln -s /nonexistent "$2/$name" || return 1 ;;
      *) mkdir "$2/$name" || return 1 ;;
    esac
  done
}

# Take entry $2 of maintainers/ into keyring $1 when it is a regular file of at most 64 KiB named
# <fingerprint>.asc that holds that key alone; prints the reason and fails otherwise
aur_maintainer_key() {
  local name="${2##*/}" size=0
  [[ -L "$2" || ! -f "$2" ]] || size=$(stat -c %s -- "$2") || return 1
  if [[ -L "$2" || ! -f "$2" || ! "$name" =~ ^${PGP_FPR_RE}\.asc$ ]]; then
    echo "no regular file named by a fingerprint of 40 or 64 uppercase hex digits"
  elif ((size > 65536)); then
    echo "larger than 64 KiB"
  # gpg imports a secret key and skips bytes around the armor, so the file is one public key block
  elif ! LC_ALL=C awk 'NR == 1 { ok = $0 == "-----BEGIN PGP PUBLIC KEY BLOCK-----" } /^-----/ { marks++ } { last = $0 }
    END { exit !(ok && marks == 2 && last == "-----END PGP PUBLIC KEY BLOCK-----") }' "$2"; then
    echo "not one armored public key block"
  elif ! pgp_take "$1" "${name%.asc}" "$2" "$1.scratch" export-clean; then
    echo "not the key ${name%.asc} alone"
  else
    return 0
  fi
  return 1
}

# gpg reads the keys of at most this many key files of maintainers/, and validate-pkg.sh --maintainers
# refuses more entries
AUR_MAINTAINERS_MAX=256

# Make keyring $1 for the signatures of AUR commits with the keys of maintainers/ directory $2 and of GPG_KEY_ID,
# and print the primary fingerprint of the key of GPG_KEY_ID; prints nothing without GPG_KEY_ID
aur_signers() {
  local own path why others=0
  local -a keys=() paths
  _pgp_ring "$1" || return 1
  if [[ -n "${2:-}" && (-e "$2" || -L "$2") ]]; then
    if [[ -L "$2" || ! -d "$2" ]]; then
      log_warn "maintainers/ is a link or no directory, so the AUR commits of its keys open the notice"
    else
      # verify gets the first 256 key files by name from run-as-builder, and the names of other entries stay out of the log
      nul_fields paths find_sorted "$2" -mindepth 1 -maxdepth 1 || return 1
      for path in "${paths[@]}"; do
        if [[ "${path##*/}" =~ ^${PGP_FPR_RE}\.asc$ && -f "$path" && ! -L "$path" ]]; then
          keys+=("$path")
        else
          others=$((others + 1))
        fi
      done
      if ((others > 0)); then
        log_warn "maintainers/ holds $others entries that are no regular file named <fingerprint>.asc, so the AUR commits of their keys open the notice"
      fi
      if ((${#keys[@]} > AUR_MAINTAINERS_MAX)); then
        log_warn "maintainers/ holds ${#keys[@]} key files, so the AUR commits of the keys past the first $AUR_MAINTAINERS_MAX by name open the notice"
      fi
      for path in "${keys[@]:0:AUR_MAINTAINERS_MAX}"; do
        why=$(aur_maintainer_key "$1" "$path") ||
          log_warn "maintainers/${path##*/}: $why, so the AUR commits of its key open the notice"
      done
    fi
  fi
  [[ -n "${GPG_KEY_ID:-}" ]] || return 0
  # gpg.conf stays out: a keyring in it can list the key twice, and gpg stops at an option it does not know
  own=$(gpg --no-options --batch --no-tty --with-colons --list-keys -- "$GPG_KEY_ID" 2>/dev/null |
    awk -F: '$1 == "pub" { keys++; want = 1; next } $1 == "fpr" && want { fpr = $10; want = 0 }
      END { if (keys == 1) print fpr }')
  if [[ -z "$own" ]] || ! gpg --no-options --batch --no-tty --armor --export -- "$own" >"$1.own" ||
    ! pgp_take "$1" "$own" "$1.own" "$1.scratch" export-clean; then
    log_warn "The keyring holds no one public key of GPG_KEY_ID $GPG_KEY_ID, so the AUR author marks own commits"
    return 0
  fi
  printf '%s\n' "$own"
}

# Print the name and the email of the author of the AUR pushes, a line each, as git writes them in a commit of clone $1
aur_author() {
  local ident email
  # git drops blanks, <, > and some punctuation at the ends of the author it writes in a commit
  ident=$(GIT_AUTHOR_NAME="${GIT_AUTHOR_NAME:-aurtomator}" GIT_AUTHOR_EMAIL="${GIT_AUTHOR_EMAIL:-aurtomator@users.noreply.github.com}" \
    git -C "$1" var GIT_AUTHOR_IDENT) || {
    log_err "'git var' failed with exit code $? on the author of the AUR pushes"
    return 1
  }
  ident=${ident% * *}
  email=${ident#*<}
  printf '%s\n%s\n' "${ident%% <*}" "${email%>}"
}

# Print 1 when commit $2 of AUR clone $1 names the author of the AUR pushes, whatever its signature, and nothing when
# it does not; fails when git fails
aur_by_author() {
  local author made
  author=$(aur_author "$1") || return 1
  made=$(pgp_git -C "$1" log -1 --format=%an%n%ae "$2") || {
    log_err "'git log' failed with exit code $? on the author of the AUR head"
    return 1
  }
  [[ "$made" != "$author" ]] || echo 1
}

# Print the newest own commit from $2 of AUR clone $1: the first with a good signature of fingerprint $3, expired keys
# too, else in a log without signatures of $3 the first of the AUR author; exit code 2 when revoked keys made them all
aur_own_commit() {
  local author
  local -a list chunk
  local i j found own="" named="" signed=""
  git -C "$1" rev-parse --verify --quiet "$2^{commit}" >/dev/null || return 1
  author=$(aur_author "$1") || return 1
  nul_fields list pgp_git -C "$1" log -z --format='%H%x00%an%x00%ae' "$2" || {
    log_err "'git log' failed with exit code $? on the authors of the AUR clone"
    return 1
  }
  for ((i = 0; i + 2 < ${#list[@]}; i += 3)); do
    [[ "${list[i + 1]}"$'\n'"${list[i + 2]}" != "$author" ]] || {
      named=${list[i]}
      break
    }
  done
  for ((i = 0; ${#3} > 0 && i < ${#list[@]}; i += 48)); do
    chunk=()
    for ((j = i; j < i + 48 && j < ${#list[@]}; j += 3)); do
      chunk+=("${list[j]}")
    done
    found=$(pgp_git -C "$1" log -z --no-walk=unsorted --format='%H%x00%G?%x00%GP' "${chunk[@]}" |
      KEY="$3" LC_ALL=C awk -v RS='\0' '{ field[NR % 3] = $0 }
        NR % 3 == 0 && field[0] "" == ENVIRON["KEY"] "" {
          signed = 1
          if (own == "" && field[2] ~ /^[GUXY]$/) own = field[1]
        }
        END { print signed + 0, own }') || {
      log_err "'git log' failed with exit code $? on the signatures of the AUR clone"
      return 1
    }
    [[ "$found" != 1* ]] || signed=1
    own=${found#* }
    [[ -z "$own" ]] || break
  done
  [[ -n "$own" || -z "$signed" ]] || return 2
  own=${own:-$named}
  [[ -z "$own" ]] || printf '%s\n' "$own"
}

# Print the commit time of commit $2 of AUR clone $1 in UTC, in the date format $3 of git
aur_commit_time() {
  TZ=UTC0 pgp_git -C "$1" log -1 --format=%cd --date="format-local:$3" "$2"
}

# Print 1 when commit $2 of AUR clone $1 is an own commit by keyring $3 and fingerprint $4, and nothing when it is
# not; fails when git or gpg fails
aur_commit_own() {
  local own commit rc=0
  commit=$(git -C "$1" rev-parse "$2^{commit}") || return 1
  own=$(GNUPGHOME="$3" aur_own_commit "$1" "$commit" "$4") || rc=$?
  ((rc == 0 || rc == 2)) || return 1
  [[ "$own" != "$commit" ]] || echo 1
}

# Print the UTC day that dates commit $2 of AUR clone $1 for the cooldown: the day of an own commit, which $3
# marks with any text, today at the latest, else today
aur_commit_day() {
  local day today
  today=$(date -u +%F) || return 1
  day=$today
  if [[ -n "$3" ]]; then
    day=$(aur_commit_time "$1" "$2" %Y-%m-%d) || return 1
    # git prints an empty day or a year of five digits for some commit times
    valid_date "$day" || day=$today
    [[ "$day" < "$today" ]] || day=$today
  fi
  printf '%s\n' "$day"
}

# Print the day of aur_commit_day for commit $2 of AUR clone $1, with keyring $3 and maintainers/ directory $4 for
# the signers
aur_head_day() {
  local own is_own
  own=$(aur_signers "$3" "$4") || return 1
  is_own=$(aur_commit_own "$1" "$2" "$3" "$own") || return 1
  aur_commit_day "$1" "$2" "$is_own"
}

# Lines of aur_others at most: with the cuts of its texts, they stay under the 1 MiB that Hand over takes
AUR_OTHERS_MAX=1000

# Print the commits of others from $2 of AUR clone $1 above the newest own commit, or all when revoked keys made every
# signature of fingerprint $4: commit, author, signature mark, subject; good signatures on keyring $3 are trusted
aur_others() {
  local own rc=0
  local -a not=()
  [[ -z "${3:-}" ]] || local -x GNUPGHOME="$3"
  own=$(aur_own_commit "$1" "${2:-HEAD}" "${4:-}") || rc=$?
  ((rc == 0 || rc == 2)) || return 1
  [[ -n "$own" || rc -eq 2 ]] || return 0
  [[ -z "$own" ]] || not=(--not "$own")
  pgp_git -C "$1" log -z --format='%H%x00%G?%x00%GP%x00%GK%x00%an%x00%s' "${2:-HEAD}" "${not[@]}" |
    LC_ALL=C awk -v RS='\0' -v max="$AUR_OTHERS_MAX" '
      # The first bytes of a longer text, without a character cut in its middle
      function cut(text, bytes) {
        if (length(text) <= bytes) return text
        text = substr(text, 1, bytes)
        sub(/[\300-\377][\200-\277]*$/, "", text)
        return text "..."
      }
      BEGIN {
        # Controls, and the format characters and separators of Unicode, such as U+202E and U+2028
        blank = "[\001-\037\177]|\302[\200-\237\255]|\330[\200-\205\234]|\333\235|\334\217|\340\242[\220\221]|" \
          "\340\243\242|\341\240\216|\342\200[\213-\217\250-\256]|\342\201[\240-\244\246-\257]|\357\273\277|" \
          "\357\277[\271-\273]|\360\221\202\275|\360\221\203\215|\360\223\220[\260-\277]|\360\233\262[\240-\243]|" \
          "\360\235\205[\263-\272]|\363\240\200[\201\240-\277]|\363\240\201[\200-\277]"
      }
      { field[NR % 6] = $0 }
      NR % 6 == 0 {
        if (field[2] ~ /^[GU]$/ && (length(field[3]) == 40 || length(field[3]) == 64) && field[3] !~ /[^0-9A-F]/) next
        if (++n > max) next
        key = field[4]
        gsub(/[^0-9A-F]/, "", key)
        # The key of a signature outside the keyring is the one the signature claims
        if (field[2] == "N") mark = "unsigned"
        else if (field[2] ~ /^[RXY]$/) mark = "key " key (field[2] == "R" ? " revoked" : " expired")
        else if (key == "") mark = "unverified signature"
        else mark = field[2] == "B" ? "bad signature" : "unverified key " key
        author = cut(field[5], 100)
        subject = cut(field[0], 200)
        gsub(blank, " ", author)
        gsub(blank, " ", subject)
        printf "%s\t%s\t%s\t%s\n", field[1], author, mark, subject
      }' || {
    log_err "'git log' failed with exit code $? on the signatures of the AUR clone"
    return 1
  }
}

# Print aur-log for head $2 of AUR clone $1, with keyring $3 and maintainers/ directory $4 for the signers: the head
# and own or other, split by a tab, then the lines of aur_others from the head, or from its parent for an own head
aur_log() {
  local head from own is_own whose=other others=""
  head=$(git -C "$1" rev-parse "$2^{commit}") || return 1
  own=$(aur_signers "$3" "$4") || return 1
  is_own=$(aur_commit_own "$1" "$head" "$3" "$own") || return 1
  from=$head
  if [[ -n "$is_own" ]]; then
    whose=own
    from=$(git -C "$1" rev-parse -q --verify "$head^") || from=""
  fi
  if [[ -n "$from" ]]; then
    others=$(aur_others "$1" "$from" "$3" "$own") || return 1
  fi
  printf '%s\t%s\n' "$head" "$whose"
  [[ -z "$others" ]] || printf '%s\n' "$others"
}

# Commit the index, signed when GPG_KEY_ID is set, and push with 3 attempts AURTOMATOR_RETRY_DELAY
# seconds apart; the caller stages PKGBUILD and .SRCINFO
# Args: $1=clone directory, $2=version, $3=strategy (for the commit message),
#       $4=pkgrel, 1 by default, $5=arches put back, for "Add <arches> to <version>"
aur_commit_push() {
  local dir="$1" version="$2" message attempt delay sign_key key_list program url request_url
  delay=$(env_seconds AURTOMATOR_RETRY_DELAY 5) || return 1
  [[ "${4:-1}" == 1 ]] || version+="-$4"
  message="$version release from $3"
  [[ -z "${5:-}" ]] || message="Add $5 to $version"
  log_info "Pushing to AUR"
  # These variables and the option take precedence over the git config of the user, whatever file or variable holds it
  local -x GIT_AUTHOR_NAME="${GIT_AUTHOR_NAME:-aurtomator}"
  local -x GIT_AUTHOR_EMAIL="${GIT_AUTHOR_EMAIL:-aurtomator@users.noreply.github.com}"
  local -x GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME" GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
  git -C "$dir" commit --no-gpg-sign -m "$message" || {
    log_err "git commit failed in $dir"
    return 1
  }

  if [[ -n "${GPG_KEY_ID:-}" ]]; then
    # The ! on a subkey ID makes gpg sign with that subkey, as setup checks and exports it. gpg takes an ID with
    # 0x and a fingerprint with spaces, and lists fingerprints without them.
    sign_key="${GPG_KEY_ID//[[:space:]]/}"
    sign_key="${sign_key#0[xX]}"
    key_list=$(gpg --no-options --batch --with-colons --list-secret-keys -- "$GPG_KEY_ID" 2>/dev/null) || key_list=""
    if awk -F: -v id="${sign_key^^}" '
      $1 == "sec" { in_sub = 0; next }
      $1 == "ssb" { in_sub = 1; next }
      $1 == "fpr" && in_sub {
        in_sub = 0
        fpr = toupper($10)
        if (length(fpr) == 64) named = index(fpr, id) == 1
        else named = substr(fpr, length(fpr) - length(id) + 1) == id
        if (named) found = 1
      }
      END { exit !found }' <<<"$key_list"; then
      sign_key+="!"
    else
      sign_key="$GPG_KEY_ID"
    fi
    # git takes the last of both keys. gpg.format=openpgp overrides the format of the user config, and the stub
    # keeps gpg.conf out, whose local-user adds a signer.
    program=$(git -C "$dir" config --type=path --get-regexp '^gpg\.(openpgp\.)?program$' | tail -n 1) || program=""
    AUR_GPG_PROGRAM="${program#* }" git -C "$dir" -c user.signingkey="$sign_key" \
      -c gpg.openpgp.program="$AURTOMATOR_DIR/scripts/lib/gpg-sign-stub.sh" -c gpg.format=openpgp -c commit.gpgsign=true \
      commit --amend --no-edit || {
      log_err "GPG signing with key $GPG_KEY_ID failed, nothing pushed"
      return 1
    }
  fi

  url=$(git -C "$dir" remote get-url origin 2>/dev/null) || url=""
  request_url=$(aur_request_url "$url") || return 1
  git_request_begin "$request_url" || return 1
  # The AUR takes master alone, and the push config of the user does not apply
  for attempt in 1 2 3; do
    if git -C "$dir" -c push.gpgSign=false -c push.pushOption= push origin HEAD:refs/heads/master; then
      request_end
      return 0
    fi
    if [[ "$attempt" -eq 3 ]]; then
      request_end 1
      log_err "git push to AUR failed after 3 attempts"
      return 1
    fi
    log_warn "Push attempt $attempt failed, retrying in ${delay}s..."
    sleep "$delay"
  done
}
