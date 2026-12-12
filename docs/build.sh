#!/usr/bin/env bash
# Rebuild setup-guide.html from setup-guide.md.
# The result is one self-contained file: styles, script and diagrams are
# embedded, so it opens from disk with no network access.
# Needs pandoc 3 or later (macOS: brew install pandoc).
set -euo pipefail
cd "$(dirname "$0")"

pandoc setup-guide.md \
    --from gfm \
    --to html5 \
    --standalone \
    --embed-resources \
    --toc --toc-depth=2 \
    --syntax-highlighting=none \
    --metadata pagetitle="yammr setup guide" \
    --metadata lang=en \
    --css assets/style.css \
    --include-after-body assets/after-body.html \
    --output setup-guide.html

echo "wrote $(pwd)/setup-guide.html"
