# The release notes of one version: its section of CHANGELOG.md, with the lines
# of each paragraph and list item joined into one line. GitHub shows each
# newline in release notes as a line break. Headings, table rows and code
# blocks stay as they are.
# Usage: awk -v version=X.Y.Z -f packaging/release-notes.awk CHANGELOG.md
function flush() { if (buf != "") print buf; buf = "" }
/^## / { flush(); inside = ($2 == version); next }
!inside { next }
/^ *```/ { flush(); print; fence = !fence; next }
fence { print; next }
/^ *$/ || /^#/ || /^ *\|/ { flush(); print; next }
/^ *([-*+]|[0-9]+[.)]) / { flush(); buf = $0; next }
buf == "" { buf = $0; next }
{ sub(/^ +/, ""); buf = buf " " $0 }
END { flush() }
