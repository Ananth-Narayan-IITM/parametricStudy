#!/bin/bash

# --------------------------------------------------
# Mesh (.geo) variables
#
# A parameter listed in  geoParameters (Nx Ny);  is a variable of the gmsh
# file (a line such as  Nx = 100;  or  Nx=100; // cells ).  It is changed with
# sed in the case workspace; every other parameter is changed in
# calculationScript.  gridIndependence studies use meshParameters the same way.
# --------------------------------------------------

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
