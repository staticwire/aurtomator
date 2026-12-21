#!/usr/bin/env bash
# Runs the real ssh with the arguments it gets, pointed at the banner server on 127.0.0.1:$SSH_ID_PORT,
# and writes the target of the identity file that ssh loaded to $SSH_ID_DIR/ssh.loaded
rc=0
/usr/bin/ssh -v -E "$SSH_ID_DIR/ssh.log" -o HostName=127.0.0.1 -p "$SSH_ID_PORT" -o StrictHostKeyChecking=no \
  -o UserKnownHostsFile="$SSH_ID_DIR/known_hosts" "$@" || rc=$?
loaded=$(tr -d '\r' <"$SSH_ID_DIR/ssh.log" | sed -n 's/^.*identity file \(.*\) type [0-9]*$/\1/p')
[[ -z "$loaded" || ! -e "$loaded" ]] || readlink -f -- "$loaded" >"$SSH_ID_DIR/ssh.loaded"
exit "$rc"
