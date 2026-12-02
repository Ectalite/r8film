# R8Film — notices

R8Film is free software: you can redistribute it and/or modify it under the
terms of the GNU General Public License as published by the Free Software
Foundation, either version 3 of the License, or (at your option) any later
version (see `LICENSE`). It is distributed WITHOUT ANY WARRANTY.

## Third-party work

**spektrafilm** — film modeling by Andrea Volpato,
<https://github.com/andreavolpato/spektrafilm>, GPLv3.

**darktable spektrafilm module** — the engine in `R8Film-xcode/Spektra/`
(`spektra_sim.c/.h`, `spektra_core.c/.h`, `grain.h` unmodified; `sf_render.c`,
`SpektraKernels.metal` and `SpektraMetal.swift` adapted from
`src/iop/spektrafilm.c` and `src/iop/spektrafilm.cl`), Copyright (C) 2026
darktable developers, <https://github.com/darktable-org/darktable>, GPLv3.
The headers under `Spektra/common`, `Spektra/glib*` and `Spektra/json-glib`
and `sf_shim.c` are small stand-ins for the darktable, GLib and json-glib
APIs the engine uses; `sf_shim.c` carries darktable's `dt_gaussian_yvv_coeffs`
and `dt_gaussian_kernel_1d` verbatim.

**Film and paper profiles, spectral table** (`R8Film-xcode/SpektraPack/`) —
spektrafilm by Andrea Volpato, <https://github.com/andreavolpato/spektrafilm>,
licensed CC BY-SA 4.0 (`SpektraPack/SPEKTRAFILM_LICENSE.txt`). Redistributed
unmodified from data pack 0.3.3 of
<https://github.com/darktable-org/darktable-spektrafilm>.
