---
title: Issues
---

Job `status` of the workflow opens and closes issues in your repository after every run in which `check` succeeded. Run pages list it as `check-updates / status`. It reads the final status of each package: that of `publish` when `publish` handed over its statuses, and that of `check` otherwise, as after a `publish` job that failed before it reached the packages.

Before it touches issues, the job writes the run summary, which the run page shows under `check-updates / status summary`: counts of all packages and of those up to date, the other packages in a table with their README labels, and the errors of failed packages for as many as 1,000,000 bytes hold, since GitHub shows no summary of a step past 1 MiB. The log of the step Write the run summary holds each whole error.

| Title | Label | Opens on | Closes on |
|---|---|---|---|
| `❌ <package>: check failed` | `auto-update` | `check_failed` | any other status but `unchecked` |
| `❌ <package>: update failed` | `auto-update` | `update_failed` | `up_to_date`, `updated`, `downgrade`, `rebuilt` or `arch_added`, so the version is in the AUR |
| `❌ <host>: <count> packages failed to check` | `auto-update` | 5 or more failed checks on one host | fewer than 5 failed checks on the host, in runs whose check reached every package |
| `✋ <package>: update held` | `update-held` | `held`, see [Update alerts](/features/update-alerts/) | statuses that close `update failed` |
| `✋ <package>: source moved` | `update-held` | `moved`, see [Moved sources](/features/moved-sources/) | `updated`, `downgrade` or `rebuilt`, or `up_to_date` after the run compared the sources |
| `🔔 <package>: <version> notice` | `update-notice` | pushes with alert notes | maintainer, after the edit, or the notice of another version of the package |
| `🔔 <package>: commits by others in the AUR` | `update-notice` | pushes over commits of others, see [Commits of others in the AUR](#commits-of-others-in-the-aur) | next run |
| `⚠️ <package>: <version> without <arches>` | `arch-missing` | pushes without some arches, see [Versions without some arches](/features/missing-arches/) | every arch is back |
| `🚀 aurtomator <release> available` | `aurtomator-update` | newer release, see [Updates of aurtomator](/features/aurtomator-updates/) | pin reaches the latest release, or newer releases get their own issue |
| `⚠️ Packages need a python or ruby key` | `missing-key` | packages whose YAML names no source of their requirements, see [Update alerts](/features/update-alerts/) | every YAML has its key |
| `⚠️ signing key expires on <date>` | `signing-key` | pushes signed with a GPG key that expires within 30 days, see [GPG signing](/gpg-signing/#extend-the-subkey) | pushes signed with a key of another end, or with no key |
| `❌ Check AUR Package Updates failed` | `auto-update` | failed jobs, see [Failed runs](#failed-runs) | next run without failed jobs |

Runs count only the open issues of `github-actions[bot]`, the account of the job token. Issues of other accounts with the same title and label hold back no issue, name no moved source and stay open.

The issue of missing keys names such packages as far as 60000 characters hold them, the run summary of the step Create issues names every one when the issue holds fewer, and each check run edits the issue to its own list. Runs that could not read the AUR or ran out of time leave it as it is.

Packages with `upstream.pin_from` that only wait for the package of their project get no `update held` issue, and the issue of a held update of that package names them, see [pypi](/strategies/#pypi). Packages with an open `check failed` or `update failed` issue get no new issue of either kind. Runs whose error differs from the newest error of that issue add theirs to it as a comment, with the status and the run, and the time and the bytes that curl counts anew in each try, the count of bytes cut in front of a long error with the partial line after it, the path and query of a request that timed out and the names of the temp directories and files of aurtomator make no other error. Each new notice closes the open notices of the other versions of its package. Of the other kinds, packages get no second issue while one is open, and issues closed while their package fails come back in the next run. Open `update held` issues show the newest held version and its notes in their body. Each new held version adds a comment that names the old and the new version, and new notes at the same version change the body alone. Each body links the run. Errors hold text from upstream, so they stand in a code block, where links, images and mentions do not render, and keep their last 3900 bytes after a line `[first <n> bytes cut]`. Closing comments name the run and show the new status.

Packages whose YAML you delete get no further check, so the next run closes their `update failed`, `check failed`, `update held`, `source moved` and arch issues and their notices with a comment that names the deleted file. YAML files whose `name` differs from their file name get `check_failed` under the file name, and their issues stay open. Arch issues of YAML files that yq cannot read stay as they are.

Failed checks count for the host of the request they failed on, in lower case, and `api.github.com` and `github.com` are two hosts. Servers write part of the error text, so a URL in it decides nothing. Checks that failed outside a request or on an address with a port or a user name, and all failed updates, get the issue of their package. Host issues stay within 60000 characters: their errors share that room, each with its last 500 characters at least, and the packages past it are named in one line, or counted when their names do not fit either. GitHub refuses bodies over 65536 characters, and the packages of a host issue it refuses get issues of their own. Open host issues follow their packages: runs with 5 or more failed checks on the host rewrite the body and the count of the title when the failed packages differ from those the body names, and a comment names the packages that join it. Runs with fewer failed checks on the host, as when the check left packages unchecked, name the packages that join it in a comment alone. Bodies that count packages without naming them change with the count alone. When host issues close, each of their packages that fails gets its own issue in the same run.

Issues close before new ones open, so packages whose check passes and whose update fails get the check issue closed and an update issue opened in one run. Failed steps close nothing, and failed `publish` jobs close host issues alone, since those rest on the checks. In repositories with Issues turned off, the job prints a notice and opens nothing.

GitHub allows 500 writes of content an hour, and the job token has 1,000 GraphQL points an hour per repository, about 3 for each write. So the job writes one a second, counts a close with a comment as two writes, writes at most 450 times a run, and stops while fewer than 100 points would be left, which it reads from `GET /rate_limit` before every tenth write. Closes past these limits wait for the next run, as do writes that GitHub refuses for its rate limits, and the failed packages past them share one issue, `❌ <count> failed packages of run <number>`, with the first line of each error for as many as 60000 characters hold and the count of the rest, while the log of the step Write the run summary holds each whole error. GitHub asks for a minute after a refusal for its limits, so a refused issue of the failed packages gets one more try after 60 seconds, and a second refusal fails the step. Re-runs of the run open no second such issue while one of the run is open, whatever its count. That issue closes once each of its packages recovered, has an issue of its own or has no YAML. Unchecked packages keep it open when it names them.

Notices of a push are the exception: they come from the records of that push, and no later run writes them again. Notices that GitHub refuses or that come past these limits print their body in the log of the step Create issues and fail the step, so the run fails and its run issue opens, and so do the lists of commits by others that a push adds to an open notice. Closes of notices of other versions past these limits wait for a later run, which closes each version notice of a package but the newest.

## Commits of others in the AUR

Whoever can push to the AUR repository of a package, a co-maintainer for example, can add commits that the next push of aurtomator builds on, so their changes go out with a push under your name. `publish` finds the newest own commit in the AUR log, takes every commit outside its history as a commit of others, merged side branches included, and pushes over them.

With [GPG signing](/gpg-signing/), own commits carry a good signature of the key of `GPG_SIGNING_KEY`. Without signing, and in a log without such a commit, own commits are those whose author has the name and email of the AUR commits of aurtomator: `AUR_GIT_NAME` and `AUR_GIT_EMAIL`, or `aurtomator` and `aurtomator@users.noreply.github.com` without them. Anyone who pushes to the AUR repository can write that name and email into a commit, which then counts as own. Signing needs your key, so with signing on such commits open the notice.

Commits with a good signature of a key in `maintainers/` of your repository stay out of the list wherever they stand above the own commit, and the commits of others below them stay in it. Commits of revoked and expired keys open the notice. The list works without signing of your own, see [Keys of co-maintainers](/gpg-signing/#keys-of-co-maintainers).

The notice lists the commits of others newest first with the short commit, the author name, the signature mark and the subject in a code block, 20 at most and the count of the rest, and links the AUR log of the package. The marks:

| Mark | Commit |
|---|---|
| `unsigned` | carries no signature, or an X.509 signature, which aurtomator does not check |
| `bad signature` | carries a signature that does not match the commit |
| `unverified key <key ID>` | signed by a key outside `maintainers/`; the key ID of 16 hex digits is the one the signature names, and nothing checks it |
| `unverified signature` | carries a signature that names no key, such as an SSH signature or two signatures in one block |
| `key <key ID> revoked` | signed by a revoked key |
| `key <key ID> expired` | signed by an expired key, or with an expired signature |

Packages that aurtomator has not pushed yet have no own commit and get no notice. Pushes over new commits of others while the notice is open add their list to it as a comment. The next run closes the notice with a comment, unless it pushes the package over commits of others once more.

Runs that end between a push and the commit of its YAML open no notice for that push. The next run finds the version in the AUR and an own commit at the head of the AUR repository while the YAML lacks the version. It reports that commit as its own push, so the notices of the push open then, with the commits of others under that commit.

`./aurtomator.sh update-pkg <package> <version>` on your machine prints the same list as warnings before its push, with the keys of `maintainers/` and of `GPG_KEY_ID`, and opens no issue.

## Failed runs

Runs that fail in `pins`, `image` or `check` never reach job `status`. For that case, job `notify` of your calling workflow calls `notify-failure.yml` at the same pin after every result but `success`, with `actions: read` and `issues: write`. It opens one issue `❌ Check AUR Package Updates failed` with a link to the run, its branch and the names of the jobs that failed or timed out, and no second one while that issue is open. GitHub marks jobs that ran into their `timeout-minutes` as canceled, so canceled jobs count as timed out once they ran for their time limit. Runs canceled by hand before that have no failed job and get no issue. `notify-failure.yml` knows the time limits of the jobs of `check-updates.yml` alone, so jobs that you add to the calling workflow never count as timed out. Jobs in the queue when `notify` runs count as failed, since GitHub can end a run with a job that never got a runner.

## Re-runs

Re-runs of a run work on the commit of that run, and "Re-run failed jobs" keeps the statuses of the jobs it does not run, so the re-run of an older run would open and close issues over those of a newer one. Job `status` of a re-run reads the runs of the workflow first. After any completed run with a higher number, it closes and edits no issue and leaves the issue of the end of the signing key as it is. When a run with a higher number has completed and ran job `publish` or `status` in one of its attempts, it names that run in a warning and writes only the notices of the pushes of its run, which no later run writes: `🔔 <package>: <version> notice`, `🔔 <package>: commits by others in the AUR` and `⚠️ <package>: <version> without <arches>`. It opens no other issue and closes none. Packages with a notice from a newer run, which the Run line of the notice names, get no version notice from it: that notice belongs to a newer push. Notices of runs that GitHub answers 404 for hold back nothing, and a warning of the re-run names those runs. Other errors of that read fail the step, so "Re-run failed jobs" repeats it. Job `publish` of a re-run reports the pushes of the earlier attempts of its run as its own, and a newer run or the maintainer can close their notices between the attempts. Re-runs leave such notices closed: the closed issues created after the start of their run hold back a version notice or arch issue of the same title, and a notice of commits by others that lists the same commits. Closed issues of earlier runs hold nothing back, so a push of the same version again, as after a downgrade, gets a notice of its own. Runs that find their own push of the version on the AUR while the YAML lags it report the push of a run whose YAML commit is missing, and its version notice created after the commit of that push, open or closed, holds back another.
