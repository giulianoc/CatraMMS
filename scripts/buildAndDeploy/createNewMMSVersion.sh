#!/bin/bash

# nuova release:
# incremento della versione in version.txt,
# commit (git commit -a),
# tag
# push

set -e

if [ $# -ne 1 ]
then
	echo "$(date): usage $0 <commit message>"

	exit 1
fi

commitMessage=$1

scriptDir=$(cd "$(dirname "$0")" && pwd)
projectDir=$(cd "$scriptDir/../.." && pwd)

branch=$(git -C "$projectDir" branch --show-current)
if [ -z "$branch" ]
then
	echo "$(date): the project is not on a branch (detached HEAD)"

	exit 1
fi

# il commit della release fa riferimento ai commit dei submodules: devono essere già committati e pushati,
# altrimenti il tag su github non sarebbe compilabile
notReadySubmodules=$(git -C "$projectDir" submodule foreach --quiet --recursive \
	'if [ -n "$(git status --porcelain --untracked-files=no)" ]; then echo "$displaypath: uncommitted changes";
	elif [ -z "$(git branch -r --contains HEAD)" ]; then echo "$displaypath: commit not pushed"; fi')
if [ -n "$notReadySubmodules" ]
then
	echo "$(date): submodules to be committed/pushed before the release:"
	echo "$notReadySubmodules"

	exit 1
fi

git -C "$projectDir" fetch --tags origin
if [ "$(git -C "$projectDir" rev-list --count "HEAD..origin/$branch")" -gt 0 ]
then
	echo "$(date): the branch $branch is behind origin/$branch, run first git pull"

	exit 1
fi

# nuova versione: viene incrementato il terzo numero (es. 1.0.7180 -> 1.0.7181)
IFS=. read -r major minor patch < "$projectDir/version.txt"
releaseVersion="$major.$minor.$((patch + 1))"
if git -C "$projectDir" rev-parse -q --verify "refs/tags/$releaseVersion" > /dev/null
then
	echo "$(date): tag $releaseVersion already exists"

	exit 1
fi

# git commit -a: vengono committati tutti i files tracciati modificati (non i nuovi files)
echo "$(date): files to be committed in the release $releaseVersion (branch $branch):"
git -C "$projectDir" status --short --untracked-files=no

echo "$releaseVersion" > "$projectDir/version.txt"
git -C "$projectDir" commit -a -m "$commitMessage"
git -C "$projectDir" tag -a "$releaseVersion" -m "$commitMessage"
git -C "$projectDir" push origin "$branch"
git -C "$projectDir" push origin "$releaseVersion"

