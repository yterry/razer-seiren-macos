#!/usr/bin/env bash
set -euo pipefail

scripts_dir=$(cd "$(dirname "$0")" && pwd)
fixture=$(mktemp -d "${TMPDIR:-/tmp}/seiren driver version.XXXXXX")
trap 'rm -rf "${fixture:?}"' EXIT

# The fixtures must not depend on this machine's git settings, or act on the
# repository a git hook runs this test from.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
# shellcheck disable=SC2046 # The output is a list of variable names.
unset $(git rev-parse --local-env-vars)

fixture_git() {
  git -C "$repo" -c user.name=Fixture -c user.email=fixture@example.invalid "$@"
}

commit() {
  fixture_git add -A
  fixture_git commit -q --allow-empty -m "$1"
}

# set_version SHORT_VERSION [BUNDLE_VERSION]
set_version() {
  cat > "$repo/Driver/SeirenFX/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
	<key>CFBundleShortVersionString</key>
	<string>$1</string>
	<key>CFBundleVersion</key>
	<string>${2:-$1}</string>
</dict>
</plist>
PLIST
}

change() {
  echo "/* changed */" >> "$repo/Driver/SeirenFX/$1"
}

# new_repo NAME VERSION: a repository whose driver is at VERSION, without tags.
new_repo() {
  name=$1 repo="$fixture/$1"
  mkdir -p "$repo/Driver/SeirenFX"
  git init -q "$repo"
  change SeirenFX.c
  change Tests.c
  set_version "$2"
  commit "Driver $2"
}

# released_repo NAME VERSION: v1.0.0 released the driver at VERSION. The older
# v0.9.0 has driver 1.0.0, so comparing with the wrong release hides a missing bump.
released_repo() {
  new_repo "$1" 1.0.0
  fixture_git tag v0.9.0
  change SeirenFX.c
  set_version "$2"
  commit "Driver $2"
  fixture_git tag v1.0.0
}

# expect pass|fail TEXT...: run the check, and expect every TEXT in its output.
expect() {
  local wanted=$1 result=pass text
  shift
  "$scripts_dir/check-driver-version.sh" "$repo" > "$fixture/output" 2>&1 || result=fail
  if [[ "$result" != "$wanted" ]]; then
    echo "$name: expected the check to $wanted, but got $result:" >&2
    cat "$fixture/output" >&2
    exit 1
  fi
  for text in "$@"; do
    if ! grep -Fq -- "$text" "$fixture/output"; then
      echo "$name: expected \"$text\" in the output:" >&2
      cat "$fixture/output" >&2
      exit 1
    fi
  done
  echo "ok: $name"
}

released_repo "driver unchanged" 3.0.0
expect pass

released_repo "version unchanged" 3.0.0
change SeirenFX.c
commit "Change the driver"
expect fail "version 3.0.0 is not higher than 3.0.0" v1.0.0

released_repo "version raised from 3.9.0 to 3.10.0" 3.9.0
change SeirenFX.c
set_version 3.10.0
commit "Change the driver"
expect pass

released_repo "version lowered" 3.0.0
change SeirenFX.c
set_version 2.9.0
commit "Change the driver"
expect fail "version 2.9.0 is not higher than 3.0.0" v1.0.0

released_repo "only Tests.c changed" 3.0.0
change Tests.c
commit "Change the driver tests"
expect pass

released_repo "version keys differ" 3.0.0
set_version 3.0.1 3.0.0
commit "Raise one version key"
expect fail "CFBundleShortVersionString 3.0.1 but CFBundleVersion 3.0.0"

new_repo "no tags" 3.0.0
change SeirenFX.c
commit "Change the driver"
expect pass skipped

# The commit after the tags keeps them off HEAD, where every tag is ignored. The
# comma tells v1.0.0 from v1.0.0-rc1 in the message.
released_repo "tags that are not releases" 3.0.0
change SeirenFX.c
commit "Change the driver"
fixture_git tag v1.0.0-rc1
fixture_git tag nightly
commit "Change something else"
expect fail v1.0.0,

released_repo "release tag on HEAD" 3.0.0
change SeirenFX.c
commit "Change the driver"
fixture_git tag v1.1.0
expect fail v1.0.0

released_repo "new driver file" 3.0.0
change Extra.h
commit "Add a driver file"
expect fail v1.0.0 Driver/SeirenFX/Extra.h

released_repo "uncommitted driver change" 3.0.0
commit "Change something else"
change SeirenFX.c
expect fail v1.0.0

# The commit after the release tag keeps the tag off HEAD, where it is ignored.
released_repo "untracked driver file" 3.0.0
commit "Change something else"
change Extra.h
expect fail v1.0.0 "Driver/SeirenFX/Extra.h (untracked)"

released_repo "ignored driver file" 3.0.0
echo Extra.h > "$repo/.gitignore"
commit "Ignore a file name"
commit "Change something else"
change Extra.h
expect pass "is unchanged since v1.0.0"

new_repo "shallow clone source" 3.0.0
fixture_git tag v1.0.0
git clone -q --depth 1 "file://$repo" "$fixture/shallow clone"
name="shallow clone" repo="$fixture/shallow clone"
[[ "$(git -C "$repo" tag)" == v1.0.0 ]] || { echo "The shallow clone has no v1.0.0 tag" >&2; exit 1; }
expect pass skipped
