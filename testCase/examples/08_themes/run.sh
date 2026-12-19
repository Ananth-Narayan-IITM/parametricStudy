#!/bin/bash
set -e
source "$(dirname "$0")/../_common.sh"
setup_study "$EXAMPLES/08_themes"
export NO_COLOR= FORCE_COLOR=1
for t in default light colorblind mono "$EXAMPLES/08_themes/mytheme.json"; do step "theme $t"; "$PS" "$STUDY" -l --theme "$t"; done
step "a theme with a mistake"; echo '{"okay": "green"}' > "$WORK/bad.json"; "$PS" "$STUDY" -l --theme "$WORK/bad.json" || true
echo; echo "Example finished; work folder: $WORK"
