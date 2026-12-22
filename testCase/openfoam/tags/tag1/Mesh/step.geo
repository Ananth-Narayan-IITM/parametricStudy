// Backward-facing step, 2-D, one cell thick.  gmsh makes the mesh, gmshToFoam converts it.
//
// Nx and Ny are the MESH VARIABLES that parametricStudy changes in every case (geoParameters Nx Ny in
// system/paramDict).  Keep them as plain "Name = value;" lines.
Nx = 200;        // cells along the channel behind the step
Ny = 100;        // cells across the height of the channel (half of it per block)

h  = 0.01;      // step height [m]
t  = 0.001;     // thickness of the one-cell layer [m]
e  = 1e-6;      // tolerance of the bounding boxes below

Point(1) = {-5*h, h,   0};  Point(2) = {0, h,   0};  Point(3) = {20*h, h,   0};
Point(4) = {-5*h, 2*h, 0};  Point(5) = {0, 2*h, 0};  Point(6) = {20*h, 2*h, 0};
Point(7) = {0,    0,   0};  Point(8) = {20*h, 0,  0};

Line(1) = {1, 2};  Line(2) = {2, 5};  Line(3) = {5, 4};  Line(4) = {4, 1};   // inlet channel
Line(5) = {2, 3};  Line(6) = {3, 6};  Line(7) = {6, 5};                      // upper block behind the step
Line(8) = {7, 8};  Line(9) = {8, 3};  Line(10) = {2, 7};                     // lower block behind the step

Line Loop(1) = {1, 2, 3, 4};     Plane Surface(1) = {1};
Line Loop(2) = {5, 6, 7, -2};    Plane Surface(2) = {2};
Line Loop(3) = {8, 9, -5, 10};   Plane Surface(3) = {3};

Transfinite Line{1, 3}            = Nx/4 + 1;
Transfinite Line{5, 7, 8}         = Nx + 1;
Transfinite Line{2, 4, 6, 9, 10}  = Ny/2 + 1;
Transfinite Surface{1, 2, 3};
Recombine Surface{1, 2, 3};

v[] = Extrude {0, 0, t} { Surface{1, 2, 3}; Layers{1}; Recombine; };

inlet[]     = Surface In BoundingBox{-5*h-e, h-e,   -e, -5*h+e, 2*h+e, t+e};
outlet[]    = Surface In BoundingBox{20*h-e, -e,    -e, 20*h+e, 2*h+e, t+e};
upperWall[] = Surface In BoundingBox{-5*h-e, 2*h-e, -e, 20*h+e, 2*h+e, t+e};
lowerA[]    = Surface In BoundingBox{-5*h-e, h-e,   -e, e,      h+e,   t+e};
lowerB[]    = Surface In BoundingBox{-e,     -e,    -e, 20*h+e, e,     t+e};
lowerC[]    = Surface In BoundingBox{-e,     -e,    -e, e,      h+e,   t+e};
front[]     = Surface In BoundingBox{-5*h-e, -e,    -e,  20*h+e, 2*h+e, e};
back[]      = Surface In BoundingBox{-5*h-e, -e,    t-e, 20*h+e, 2*h+e, t+e};

Physical Surface("inlet")     = {inlet[]};
Physical Surface("outlet")    = {outlet[]};
Physical Surface("upperWall") = {upperWall[]};
Physical Surface("lowerWall") = {lowerA[], lowerB[], lowerC[]};
Physical Surface("front")     = {front[]};
Physical Surface("back")      = {back[]};
Physical Volume("fluid")      = {v[1], v[7], v[13]};
