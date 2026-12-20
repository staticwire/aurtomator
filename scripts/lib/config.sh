#!/usr/bin/env bash
#
# config.sh - .aurtomator.conf, the answers that setup.sh saves
#
# Sourced by lib.sh and by setup.sh.

# Print the value of a text in single quotes, as setup.sh writes it
_config_value() {
  local single="^'[^']*('\\\\''[^']*)*'\$" body
  [[ "$1" =~ $single ]] || return 1
  body="${1:1:${#1}-2}"
  printf '%s' "${body//"'\\''"/"'"}"
}

# Set the four values of the .aurtomator.conf of AURTOMATOR_DATA_DIR. The
# file is read as data, and a line of any other form stops the caller.
load_config() {
  local config="${AURTOMATOR_DATA_DIR}/.aurtomator.conf" line value n=0 rc=0 err
  # git puts a tracked file in place of the ignored one at a checkout or a
  # merge, so its values can come from any commit
  err=$(git -C "$AURTOMATOR_DATA_DIR" ls-files --error-unmatch -- .aurtomator.conf 2>&1 >/dev/null) || rc=$?
  if ((rc == 0)); then
    echo "$config is tracked by 'git', so a commit can set its values. Check them, then take the file out of the repository: 'git rm --cached .aurtomator.conf'" >&2
    return 1
  fi
  # git exits 1 for a file it does not track, and refuses a repository of another owner
  if ((rc != 1)) && [[ -e "$AURTOMATOR_DATA_DIR/.git" ]]; then
    echo "'git' cannot tell whether $config is tracked, so a commit can set its values:" >&2
    printf '%s\n' "$err" >&2
    return 1
  fi
  if [[ -L "$config" ]]; then
    echo "$config is a symbolic link, so 'setup.sh' would write the file it points to. Remove the link: 'rm .aurtomator.conf'" >&2
    return 1
  fi
  [[ -f "$config" ]] || return 0
  while IFS= read -r line || [[ -n "$line" ]]; do
    n=$((n + 1))
    [[ -n "$line" && "$line" != \#* ]] || continue
    if [[ "$line" =~ ^(GIT_AUTHOR_NAME|GIT_AUTHOR_EMAIL|GPG_KEY_ID|AUR_SSH_KEY)=(.*)$ ]] &&
      value=$(_config_value "${BASH_REMATCH[2]}"); then
      printf -v "${BASH_REMATCH[1]}" '%s' "$value"
      continue
    fi
    echo "$config: line $n is not NAME='value' for 'GIT_AUTHOR_NAME', 'GIT_AUTHOR_EMAIL', 'GPG_KEY_ID' or 'AUR_SSH_KEY'" >&2
    return 1
  done <"$config"
}
