#!/usr/bin/env bash
# Prints a Markdown document as rendered pages, two-sided, on the default printer.
# With a second argument it writes the PDF there and prints nothing.
#
#   ./scripts/print-doc.sh docs/disaster-recovery.md [out.pdf]
#
# Needs uv, and the internet the first time to fetch the Python packages.

set -euo pipefail

if [[ $# -lt 1 || $# -gt 2 || ! -f "$1" ]]; then
    echo "usage: $0 <document.md> [out.pdf]" >&2
    exit 2
fi

DOC=$1
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
PDF=${2:-$TMP/$(basename "$DOC" .md).pdf}

uv run --quiet --no-project \
    --with markdown-it-py==4.2.0 --with mdit-py-plugins==0.8.0 --with weasyprint==70.0 \
    python - "$DOC" "$PDF" <<'PY'
import re
import sys

from markdown_it import MarkdownIt
from mdit_py_plugins.anchors import anchors_plugin
from mdit_py_plugins.tasklists import tasklists_plugin
from weasyprint import HTML

CSS = """
@page { size: A4; margin: 15mm 16mm;
        @bottom-center { content: counter(page) " / " counter(pages); font: 8pt sans-serif } }
body { font: 10pt/1.4 sans-serif }
h1, h2, h3, h4 { break-after: avoid; line-height: 1.2 }
h2 { border-bottom: 1px solid #999 }
code { font-family: monospace; font-size: .9em }
pre { background: #f2f2f2; padding: 6px; font-size: 8pt; white-space: pre-wrap; break-inside: avoid }
table { border-collapse: collapse; width: 100%; font-size: 9pt; break-inside: avoid }
td, th { border: 1px solid #999; padding: 3px 5px; text-align: left; vertical-align: top }
blockquote { border-left: 3px solid #999; margin-left: 0; padding-left: 10px }
a { color: inherit }
.contains-task-list { list-style: none; padding-left: 4px }
"""

doc, pdf = sys.argv[1:]
md = MarkdownIt("commonmark").enable("table").use(tasklists_plugin).use(anchors_plugin, max_level=4)
with open(doc, encoding="utf-8") as source:
    body = md.render(source.read())
# WeasyPrint puts the checkbox on a line of its own, so it becomes a character.
body = re.sub(r'<input class="task-list-item-checkbox"[^>]*>',
              lambda m: "\u2611 " if "checked=" in m[0] else "\u2610 ", body)
HTML(string=f"<meta charset=utf-8><style>{CSS}</style>{body}").write_pdf(pdf)
PY

if [[ $# -eq 2 ]]; then
    echo "Wrote $PDF"
else
    lp -o sides=two-sided-long-edge "$PDF"
fi
