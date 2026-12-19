#!/bin/bash
set -e
source "$(dirname "$0")/../_common.sh"
setup_study "$EXAMPLES/13_store_all_time"
mkdir -p "$WORK/bin"
cat > "$WORK/bin/reconstructPar" <<'EOS'
#!/bin/bash
echo "reconstructPar $@"
for t in 20 40 60; do mkdir -p "$t"; echo data > "$t/U"; done
EOS
chmod +x "$WORK/bin/reconstructPar"; export PATH="$WORK/bin:$PATH"
step "run with storeAllTime yes"; ps -y
echo "archived times: $(ls "$STUDY/parametricStudy/ex1" | grep -E '^[0-9]+$' | tr '\n' ' ')"
step "the same with storeAllTime no"
sed -i 's/^storeAllTime yes;/storeAllTime no;/' "$STUDY/system/paramDict"
ps -d -y
echo "archived times: $(ls "$STUDY/parametricStudy/ex1" | grep -E '^[0-9]+$' | tr '\n' ' ')"
echo; echo "Example finished; work folder: $WORK"
