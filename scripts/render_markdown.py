"""Render a Markdown document to a print-ready HTML file.

Used to produce docs/requirements.pdf. The HTML is written next to the source
and handed to a headless Chromium (Edge on this machine) for --print-to-pdf.
"""

import sys
from pathlib import Path

import markdown

CSS = """
@page { size: A4; margin: 18mm 16mm 20mm 16mm; }

html { -webkit-print-color-adjust: exact; print-color-adjust: exact; }

body {
  font: 10.5pt/1.55 "Segoe UI", -apple-system, "Helvetica Neue", Arial, sans-serif;
  color: #1a1d23;
  margin: 0;
}

h1 {
  font-size: 22pt; letter-spacing: -0.02em; margin: 0 0 2pt;
  padding-bottom: 8pt; border-bottom: 2.5pt solid #2f6feb; color: #12151a;
}
h2 {
  font-size: 14pt; margin: 20pt 0 7pt; padding-top: 6pt;
  border-top: 0.75pt solid #d9dee6; color: #12151a;
  page-break-after: avoid;
}
h3 { font-size: 11.5pt; margin: 13pt 0 5pt; color: #2b3038; page-break-after: avoid; }
h1 + p, h2 + p, h3 + p { margin-top: 4pt; }

p, li { orphans: 3; widows: 3; }
p { margin: 0 0 7pt; }
ul, ol { margin: 0 0 8pt; padding-left: 17pt; }
li { margin-bottom: 2.5pt; }

strong { font-weight: 650; color: #12151a; }

code {
  font: 9pt/1.4 "Cascadia Mono", Consolas, "SF Mono", monospace;
  background: #f2f4f7; padding: 1pt 3.5pt; border-radius: 3pt;
  color: #b3306b; word-break: break-word;
}
pre {
  background: #f7f9fb; border: 0.75pt solid #dde3ea; border-left: 2.5pt solid #2f6feb;
  border-radius: 4pt; padding: 8pt 10pt; overflow-x: auto;
  page-break-inside: avoid; margin: 0 0 9pt;
}
pre code { background: none; padding: 0; color: #22262c; font-size: 8.6pt; }

table {
  border-collapse: collapse; width: 100%; margin: 0 0 11pt;
  font-size: 9.2pt; page-break-inside: avoid;
}
th {
  background: #eef2f7; text-align: left; font-weight: 650;
  padding: 5pt 7pt; border: 0.75pt solid #d3dae3; color: #12151a;
}
td { padding: 4.5pt 7pt; border: 0.75pt solid #e2e7ee; vertical-align: top; }
tr:nth-child(even) td { background: #fafbfd; }

blockquote {
  margin: 0 0 10pt; padding: 7pt 11pt;
  background: #fff8e8; border-left: 2.5pt solid #d99b16;
  color: #4a3a12; page-break-inside: avoid;
}
blockquote p { margin: 0; }
blockquote p + p { margin-top: 5pt; }

hr { border: none; border-top: 0.75pt solid #dde3ea; margin: 16pt 0; }

a { color: #2f6feb; text-decoration: none; word-break: break-all; }

h2 { page-break-before: auto; }
"""


def main() -> None:
    src = Path(sys.argv[1])
    out = Path(sys.argv[2])

    text = src.read_text(encoding="utf-8")
    body = markdown.markdown(
        text,
        extensions=["tables", "fenced_code", "toc", "attr_list", "md_in_html"],
    )

    html = (
        "<!doctype html>\n"
        '<html lang="en"><head><meta charset="utf-8">'
        "<title>DevOps Case Study - Requirements</title>"
        f"<style>{CSS}</style></head><body>\n{body}\n</body></html>\n"
    )
    out.write_text(html, encoding="utf-8")
    print(f"wrote {out} ({len(html)} bytes)")


if __name__ == "__main__":
    main()
