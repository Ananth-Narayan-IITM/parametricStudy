#!/bin/bash

# --------------------------------------------------
# Mesh (.geo) variables
#
# A parameter listed in  geoParameters (Nx Ny);  is a variable of the gmsh
# file (a line such as  Nx = 100;  or  Nx=100; // cells ).  It is changed with
# sed in the case workspace; every other parameter is changed in
# calculationScript.  A study whose parameters are all geoParameters is a grid
# independence study; a mix of both kinds is allowed.
# --------------------------------------------------

# Read the parameter setup of one paramDict and derive the study type:
#
#   parameters (A B C);  geoParameters (B C);
#
#   no geoParameters             -> parametricStudy
#   every parameter is geo       -> gridIndependence
#   some of them are geo         -> gridIndependence+parametricStudy
#
# A study type written in the paramDict is no longer needed.  The old form
# "meshParameters (Nx Ny);" without "parameters" still works (all of them geo).
# Sets PD_NAMES, PD_GEO, PD_STUDY, PD_LEGACY.
param_load_dict() {
    local dict=$1 n g count=0

    PD_NAMES=($(foamDictionary "$dict" -entry parameters -value 2>/dev/null | tr -d '();'))
    PD_GEO=($(foamDictionary "$dict" -entry geoParameters -value 2>/dev/null | tr -d '();'))
    PD_LEGACY=0

    if [ ${#PD_NAMES[@]} -eq 0 ]; then
        PD_NAMES=($(foamDictionary "$dict" -entry meshParameters -value 2>/dev/null | tr -d '();'))
        if [ ${#PD_NAMES[@]} -gt 0 ]; then
            PD_GEO=("${PD_NAMES[@]}")
            PD_LEGACY=1
        fi
    fi

    for n in "${PD_NAMES[@]}"; do
        for g in "${PD_GEO[@]}"; do
            [ "$n" == "$g" ] && { count=$((count + 1)); break; }
        done
    done

    if [ "$count" -eq 0 ]; then
        PD_STUDY=parametricStudy
    elif [ "$count" -eq ${#PD_NAMES[@]} ]; then
        PD_STUDY=gridIndependence
    else
        PD_STUDY="gridIndependence+parametricStudy"
    fi
}

# True when the parameter is declared in geoParameters.
is_geo_param() {
    local name=$1 g

    for g in "${geoParamNames[@]}"; do
        [ "$g" == "$name" ] && return 0
    done
    return 1
}

# Does <file> contain a line "name = value;" ?
geo_has_variable() {
    local file=$1 name=$2

    [ -f "$file" ] && grep -Eq "^[[:space:]]*${name}[[:space:]]*=" "$file"
}

# Set  name = value;  in the mesh file of the current workspace.  Indentation
# and a trailing comment on the line are kept.
update_gmsh_parameter() {

    local gmshFile paramName=$1 paramValue=$2

    gmshFile=$(foamDictionary system/paramDict -entry meshFile -value | tr -d '"')

    if [ ! -f "$gmshFile" ]; then
        ui_error "Mesh file not found: $gmshFile"
        return 1
    fi

    if ! geo_has_variable "$gmshFile" "$paramName"; then
        ui_error "No line '$paramName = <value>;' in $gmshFile"
        return 1
    fi

    sed -i -E "s|^([[:space:]]*${paramName}[[:space:]]*=[[:space:]]*)[^;]*;|\1${paramValue};|" "$gmshFile"
}
