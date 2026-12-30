#!/bin/bash
# parametricStudy chain seed (continueFromPrevious): run on the node, in the case folder, before the case script.
#
#   .chain/prev/   the last written time of the PREVIOUS case of the chain (its fields, without uniform/)
#   0.orig/        the BASE case's fields: boundary conditions with macros ($enableEHD, #calc, #include ...)
#   calculationScript  already holds the parameter values of THIS case
#
# Result: 0.orig and 0 hold, for every field,
#   internalField   of the previous result    (the solution continues)
#   boundaryField   of the base case, EXPANDED for the values of this case (the new step is applied)
# A field that exists only in the base case is taken as it is; a file that is no field (no boundaryField) comes from
# the previous result.  Works for ascii and binary fields: the previous file is cut at its boundaryField with
# head -c (bytes), the new boundaryField is text made by foamDictionary -expand.
# (A base case without 0.orig uses its 0.)  Nothing from the previous result's boundary conditions survives: that is what made a step repeat the first one.
set -u
say() { echo "[chain] $*"; }
[ -d .chain/prev ] || { say "no previous result in .chain/prev"; exit 3; }
BASE=0.orig
[ -d "$BASE" ] || BASE=0 # a base case without 0.orig keeps its fields in 0
rm -rf 0.chain
cp -a .chain/prev 0.chain || { say "cannot copy the previous result"; exit 3; }
rm -rf 0.chain/uniform

merged=0
taken=0
while IFS= read -r -d '' f; do
    rel=${f#"$BASE"/}
    mkdir -p "0.chain/$(dirname "$rel")"
    if [ ! -f "0.chain/$rel" ]; then
        cp -a "$f" "0.chain/$rel" && taken=$((taken + 1))
        continue
    fi
    off=$(grep -a -b '^boundaryField' "0.chain/$rel" | tail -n 1 | cut -d: -f1)
    [ -n "$off" ] || continue # no field: the previous file stays
    if ! command -v foamDictionary >/dev/null 2>&1; then
        say "foamDictionary not found: it is needed to apply the boundary conditions of this case to the previous result (is the OpenFOAM environment loaded? envScript in nodes.conf)"
        exit 3
    fi
    exp=$(mktemp)
    if ! foamDictionary "$f" -expand > "$exp" 2> "$exp.err"; then
        say "cannot expand the boundary conditions of $f:"
        sed 's/^/    /' "$exp.err" | head -n 20
        rm -f "$exp" "$exp.err"
        exit 3
    fi
    bc=$(foamDictionary "$exp" -entry boundaryField -value 2> "$exp.err")
    if [ -z "$bc" ]; then
        say "$f has no boundaryField after expanding:"
        head -n 10 "$exp.err"
        rm -f "$exp" "$exp.err"
        exit 3
    fi
    rm -f "$exp" "$exp.err"
    {
        head -c "$off" "0.chain/$rel"
        printf 'boundaryField'
        printf '%s\n' "$bc"
        printf '\n// ************************************************************************* //\n'
    } > "0.chain/$rel.new" && mv "0.chain/$rel.new" "0.chain/$rel" || { say "cannot write $rel"; exit 3; }
    merged=$((merged + 1))
done < <(find "$BASE" -type f -print0)

rm -rf 0 0.orig
mv 0.chain 0.orig
cp -a 0.orig 0
info=$(cat .chain/info 2> /dev/null)
rm -rf .chain
say "start from the previous result (${info:-?}): $merged field(s) with the boundary conditions of this case, $taken taken from the base case"
exit 0
