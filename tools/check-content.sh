#!/bin/sh
# Fails if a tracked file could bring in something that is not ours to ship under GPL-2.0.
# It catches files and tell-tale text; it cannot tell where hand-written code came from.
cd "$(dirname "$0")/.." || exit 1
self=tools/check-content.sh
bad=0
fail() { echo "content check: $*"; bad=1; }

# 1. Only these kinds of file belong here (no drivers, installers, firmware, captures or libraries).
for f in $(git ls-files); do
    case "$f" in
        *.m|*.h|*.c|*.md|*.sh|*.yml|*.plist|*.svg|*.png|*.icns|Makefile|LICENSE|.gitignore) ;;
        *) fail "file type not allowed: $f" ;;
    esac
    case "$(head -c 4 "$f" | od -An -tx1 | tr -d ' \n')" in
        4d5a*|cffaedfe|cefaedfe|cafebabe|7f454c46|504b0304|d4c3b2a1|0a0d0d0a) fail "program, archive or capture inside: $f" ;;
    esac
done

# 2. Licence text that does not fit GPL-2.0, in source files.
git grep -n -i -E 'all rights reserved|proprietary|confidential|microsoft corporation' -- '*.m' '*.h' '*.c' && fail "licence notice that needs a look"
git grep -n 'SPDX-License-Identifier' -- . ":!$self" | grep -v -E 'SPDX-License-Identifier: *(GPL-2\.0|LGPL-2\.1|MIT|BSD-[23])' && fail "licence not compatible with GPL-2.0"

# 3. Names that decompilers give, or the vendor's binaries by file name.
git grep -n -w -E '(FUN|DAT|sub|loc)_[0-9a-fA-F]{6,}' -- . ":!$self" && fail "looks like decompiler output"
git grep -n -i -E 'fl2000\.(sys|inf|cat|kext)|IOProxy(Framebuffer|VideoCard)' -- . ":!$self" && fail "names a vendor driver file"

# 4. libusb is the only outside library.
grep -o -E '(^| )-l[A-Za-z0-9_.+-]+' Makefile | tr -d ' ' | grep -v -x -e '-lusb-1.0' && fail "new library: check its licence"

[ $bad = 0 ] && echo "content check: OK"
exit $bad
