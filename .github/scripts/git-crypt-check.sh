#!/usr/bin/env bash
# Fails unless the staged copy of each given file is encrypted with git-crypt.
# It reads only the first 10 bytes of each staged blob, where git-crypt puts
# its header, and never prints them.
set -euo pipefail

header=00474954435259505400 # \0GITCRYPT\0

status=0
for path in "$@"; do
  set +o pipefail
  start=$(git cat-file blob ":$path" 2>/dev/null | head -c 10 | od -An -tx1 | tr -d ' \n')
  set -o pipefail
  if [[ $start != "$header" ]]; then
    echo "$path: the staged file isn't encrypted with git-crypt. Unstage it with" \
      "'git restore --staged $path', and run 'git-crypt unlock' before staging it again."
    status=1
  fi
done
exit $status
