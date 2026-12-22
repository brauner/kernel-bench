#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# sources.sh REPO DIR [COMMIT [SINCE]]
#
# Makes the large inputs of the cases in DIR, from a repository of the kernel:
# what "sources" in a host file names. Files that are there are kept.
#   linux.tar.zst      the source at COMMIT, for the kernel builds and for tar
#   linux-history.git  the commits before it, not older than SINCE, for git
#   text.4g            what "git log -p" of that repository prints, again and again
#                      until it has 4 GiB, for the text pipelines of usecase.sh
REPO=$1 DIR=$2 COMMIT=${3:-55b53566aca7ffffa2b0447ffc02e6b1dabca634} SINCE=${4:-2026-11-01}
[ -d "$REPO" ] && [ -n "$DIR" ] || { sed -n '3,10s/^# *//p' "$0"; exit 1; }
set -e -o pipefail
COMMIT=$(git -C "$REPO" rev-parse --verify "$COMMIT^{commit}")
mkdir -p "$DIR"
if [ ! -e "$DIR/linux.tar.zst" ]; then
	git -C "$REPO" archive --prefix=linux/ "$COMMIT" | zstd -q -T0 > "$DIR/linux.tar.zst.new"
	mv "$DIR/linux.tar.zst.new" "$DIR/linux.tar.zst"
fi
if [ ! -e "$DIR/linux-history.git" ]; then
	rm -rf "$DIR/linux-history.git.new"
	git init -q --bare -b main "$DIR/linux-history.git.new"
	git -C "$DIR/linux-history.git.new" fetch -q --no-tags --shallow-since="$SINCE" "file://$(realpath "$REPO")" "$COMMIT:refs/heads/main"
	git -C "$DIR/linux-history.git.new" repack -q -a -d
	mv "$DIR/linux-history.git.new" "$DIR/linux-history.git"
fi
if [ ! -e "$DIR/text.4g" ]; then
	git -C "$DIR/linux-history.git" -c log.showRoot=false log -p > "$DIR/text.part"
	[ -s "$DIR/text.part" ]
	# head ends the loop with a SIGPIPE, which is not an error here.
	(while cat "$DIR/text.part"; do :; done 2> /dev/null || :) | head -c $((4 << 30)) > "$DIR/text.4g.new" || [ "$(stat -c %s "$DIR/text.4g.new")" = $((4 << 30)) ]
	rm -f "$DIR/text.part"
	mv "$DIR/text.4g.new" "$DIR/text.4g"
fi
echo "$DIR: linux.tar.zst $(du -h "$DIR/linux.tar.zst" | cut -f1), linux-history.git $(du -sh "$DIR/linux-history.git" | cut -f1), $(git -C "$DIR/linux-history.git" rev-list --count main) commits"
