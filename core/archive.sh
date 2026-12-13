#!/bin/bash

archive_case() {

  caseName=$1
  logFile="parametricLogs/log.Allrun.${caseName}"

  dest="${PARAMETRIC_STUDY_DIR:-parametricStudy}/${caseName}"
  mkdir -p "$dest"

  ui_info "Archiving case: $caseName"

  # Base folders
  copy_item 0 "$dest/"
  copy_item constant "$dest/"
  copy_item system "$dest/"
  copy_item postProcessing "$dest/" 2>/dev/null
  copy_item calculationScript "$dest/"

  # Keep the case runnable so it can seed the next chained case.
  for f in Allrun AllrunSimple Allclean preProcessing updateRunScript postProcess collectLocalNu; do
    if [ -f "$f" ]; then
      copy_item "$f" "$dest/"
    fi
  done

  for f in runScript*.py; do
    [ -f "$f" ] || continue
    copy_item "$f" "$dest/"
  done

  if [ -d 0.orig ]; then
    copy_item 0.orig "$dest/"
  fi

  # --------------------------------------------------
  # Archive mesh source (.geo) preserving Mesh/ folder
  # --------------------------------------------------

  meshFile=$(foamDictionary system/paramDict -entry meshFile -value | tr -d '"')

  if [ -f "$meshFile" ]; then
    meshDir=$(dirname "$meshFile")
    ui_info "Archiving mesh source: $meshFile"
    mkdir -p "$dest/$meshDir"
    copy_item "$meshFile" "$dest/$meshDir/"
  fi

  # ---------------------------------------------
  # Copy time directories (solution folders)
  # ---------------------------------------------
  for d in */; do

    dir=${d%/}

    if [[ "$dir" == "0" ||
      "$dir" == "constant" ||
      "$dir" == "system" ||
      "$dir" == "postProcessing" ||
      "$dir" == parametric* ||
      "$dir" == processor* ]]; then
      continue
    fi

    if [[ "$dir" =~ ^[0-9]+([.][0-9]*)?([eE][+-]?[0-9]+)?$ ]]; then
      ui_debug "Archiving time directory: $dir"
      copy_item "$dir" "$dest/"
    fi
  done

  # A manually terminated case: say so inside the archive and, when the latest
  # data could not be reconstructed, keep the decomposed folders.
  if [ -f TERMINATED.txt ]; then
    copy_item TERMINATED.txt "$dest/"
  fi
  if [ -f .keep_processors ]; then
    for d in processor*/; do
      [ -d "$d" ] && copy_item "${d%/}" "$dest/"
    done
  fi

  # Copy engine summary log
  if [ -f "$logFile" ]; then
    copy_item "$logFile" "$dest/"
  else
    ui_warn "Log file not found for $caseName"
  fi

  # Copy full command log produced by Allrun.
  # In the parametric engine it lives outside the case so that a case
  # Allclean script cannot delete it.
  fullLog="${PARAMETRIC_LOG_DIR}/full.${caseName}.log"

  if [ -f "$fullLog" ]; then
    copy_item "$fullLog" "$dest/log.Allrun.full"
  elif [ -f "log.Allrun.full" ]; then
    copy_item "log.Allrun.full" "$dest/log.Allrun.full"
  elif [ -f "log.Allrun" ]; then
    copy_item "log.Allrun" "$dest/log.Allrun.full"
  fi
}
