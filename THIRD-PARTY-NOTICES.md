# Third-Party Notices

BloodFS is released under the Apache License 2.0 (see [LICENSE](LICENSE)). It
incorporates or derives from the following third-party works. Each entry lists the
origin, the upstream copyright notice, and the license that applies.

This file is curated for the binary shipped in BloodFS 0.1.0, which is built with the
pinned Blood toolchain (`0.0.24` in [`workspace.blood`](workspace.blood)) and the Blood
packages `http`, `html`, `schedule`, `tls`, `tls.io`, and `xml`, compiled together with
Blood's `std`. It is modeled on Blood's own `THIRD-PARTY-NOTICES.md`; when the Blood pin
changes, diff Blood's notices against the previous pin and update this file in the same
change. `scripts/gen-notices.sh --check` verifies that this file, `LICENSE`, `NOTICE`,
and `UNICODE-LICENSE.txt` are present and mention the pinned Blood version.

## Blood — MIT License

BloodFS is written in the Blood language and compiled with the Blood toolchain. The
Blood standard library (`std`) and packages (`pkg/http`, `pkg/html`, `pkg/schedule`,
`pkg/tls`, `pkg/tls/io`, `pkg/xml`) are compiled into the BloodFS binary.

- Copyright (c) 2026 Anomaly
- Licensed under the MIT License (text below)
- Source: <https://github.com/anomalyco/blood>
- Pinned release: `v0.0.24` (see `workspace.blood` and `package.lock`)

## Unicode License V3

Unicode character data and property tables used by `std/unicode.blood` and
`std/url/idna/data.blood` are Copyright © 1991-2026 Unicode, Inc. Licensed under the
Unicode License V3; the full text is in [UNICODE-LICENSE.txt](UNICODE-LICENSE.txt)
(reproduced in each packaged release and copied into the container image under
`/licenses/`).

## FDLIBM — LicenseRef-FDLIBM

The `erf` and `erfc` piecewise rational approximation coefficients in
`std/math/special.blood` (and the `expm1` / `log2` / `log10` constants carried through
`musl` in `std/math/exp.blood`) derive from Sun Microsystems' FDLIBM (`s_erf.c`,
`s_expm1.c`).

- Licensed under `LicenseRef-FDLIBM` (Sun Microsystems permissive notice below)
- Source: <https://www.netlib.org/fdlibm/>

```text
Copyright (C) 1993 by Sun Microsystems, Inc. All rights reserved.

Developed at SunPro, a Sun Microsystems, Inc. business.
Permission to use, copy, modify, and distribute this software
is freely granted, provided that this notice is preserved.
```

## Żmij — MIT License

The shortest round-trip IEEE-754 decimal formatting algorithm and power-of-ten table
layout in `std/text/f32.blood` and `std/text/f64.blood` follow Victor Zverovich's Żmij.

- Copyright (c) 2025 Victor Zverovich
- Licensed under the MIT License (text below)
- Source: <https://github.com/vitaut/zmij>

## Dragonbox — Apache License 2.0 with LLVM Exceptions

The shorter-interval check for exact powers of two and register layout conventions in
`std/text/f32.blood` and `std/text/f64.blood` follow Dragonbox. Dragonbox is
dual-licensed under the Apache License, Version 2.0 with LLVM Exceptions or the Boost
Software License 1.0; Blood uses it under the Apache License, Version 2.0 with LLVM
Exceptions (Apache-2.0 text: [LICENSE](LICENSE); LLVM exception text below).

- Copyright 2020-2025 Junekey Jeon
- Source: <https://github.com/jk-jeon/dragonbox>

## Zstandard — BSD License

The 4 KiB backward-DP match planner in `std/compress/deflate/encode/dp.blood`
(`plan_longest`) and `std/compress/deflate/encode/dispatch.blood` (`deflate_planned`) is
re-implemented in Blood from Meta's Zstandard optimal parser.

- Copyright (c) Meta Platforms, Inc. and affiliates. All rights reserved.
- Licensed under the BSD License (text below), selected from upstream's dual license.
- Source: <https://github.com/facebook/zstd>

## libdeflate — MIT License

The dual-link lazy match search in `std/compress/deflate/encode/mid.blood`
(`lazy_probe` and its surrounding probe, scoring, and two-byte skip logic) is
re-implemented in Blood from libdeflate's `deflate_compress.c`.

- Copyright 2016 Eric Biggers
- Copyright 2024 Google LLC
- Licensed under the MIT License (text below)
- Source: <https://github.com/ebiggers/libdeflate>

## Other Blood upstream notices (not compiled into the BloodFS binary)

Blood's own `THIRD-PARTY-NOTICES.md` also covers components used by packages BloodFS
does not link: Ghostty tables (`pkg/terminal`, `pkg/vt`, `pkg/ui`), notcurses
(`pkg/terminal`), the Brotli static dictionary (`pkg/brotli`), Project Wycheproof test
vectors (`pkg/tls/*_tests`, `std/crypto/*_tests` — tests only), the musl-derived wasm
math routines in the compiler runtime, image-rs (`pkg/image`), tree-sitter-javascript
(`pkg/tree_sitter`), jsdiff (`pkg/diff`), OpenCode (`pkg/diff`), OpenTUI
(`pkg/terminal`), 1BRC, Zoekt, wayland-protocols, and wlr-protocols. Those components
are not shipped in BloodFS binaries or images; their notices remain in Blood's
distribution and in the pinned toolchain if it is redistributed.

No GPL, AGPL, LGPL, SSPL, BUSL, FSL, or proprietary code is intentionally included.
No AWS, Cloudflare, or Anomaly source code is copied into BloodFS; see
[docs/CLEAN-ROOM.md](docs/CLEAN-ROOM.md).

## Note on notices generation

There is no Blood-native dependency-license scanner. `scripts/gen-notices.sh` is a
deterministic check (not an auto-generator): it verifies that the required notice files
exist with their expected content markers, that project `.blood` files carry SPDX
headers, and that this file matches the pinned Blood toolchain version. Blood-inherited
entries are curated by hand from Blood's `THIRD-PARTY-NOTICES.md` at the pinned tag and
reviewed whenever the pin changes. Future code contributions that adapt third-party
code must update this file in the same change (see [CONTRIBUTING.md](CONTRIBUTING.md)).

## MIT License

The MIT License below applies to each component above marked "MIT License", with the
copyright holder and year named in that component's entry:

> Permission is hereby granted, free of charge, to any person obtaining a copy of this
> software and associated documentation files (the "Software"), to deal in the Software
> without restriction, including without limitation the rights to use, copy, modify,
> merge, publish, distribute, sublicense, and/or sell copies of the Software, and to
> permit persons to whom the Software is furnished to do so, subject to the following
> conditions:
>
> The above copyright notice and this permission notice shall be included in all copies
> or substantial portions of the Software.
>
> THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED,
> INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A
> PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT
> HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF
> CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE
> OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

## Apache License 2.0

The Apache License, Version 2.0 applies to Dragonbox (with the LLVM Exceptions below)
and to BloodFS itself; the full license text is in [LICENSE](LICENSE).

## LLVM Exceptions to the Apache 2.0 License

> As an exception, if, as a result of your compiling your source code, portions
> of this Software are embedded into an Object form of such source code, you
> may redistribute such embedded portions in such Object form without complying
> with the conditions of Sections 4(a), 4(b) and 4(d) of the License.
>
> In addition, if you combine or link compiled forms of this Software with
> software that is licensed under the GPLv2 ("Combined Software") and if a
> court of competent jurisdiction determines that the patent provision (Section
> 3), the indemnity provision (Section 9) or other Section of the License
> conflicts with the conditions of the GPLv2, you may retroactively and
> prospectively choose to deem waived or otherwise exclude such Section(s) of
> the License, but only in their entirety and only with respect to the Combined
> Software.

## BSD License (Zstandard)

The BSD License below applies to the Zstandard component listed above:

```text
BSD License

For Zstandard software

Copyright (c) Meta Platforms, Inc. and affiliates. All rights reserved.

Redistribution and use in source and binary forms, with or without modification,
are permitted provided that the following conditions are met:

 * Redistributions of source code must retain the above copyright notice, this
   list of conditions and the following disclaimer.

 * Redistributions in binary form must reproduce the above copyright notice,
   this list of conditions and the following disclaimer in the documentation
   and/or other materials provided with the distribution.

 * Neither the name Facebook, nor Meta, nor the names of its contributors may
   be used to endorse or promote products derived from this software without
   specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND
ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED
WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE FOR
ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES
(INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES;
LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON
ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
(INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS
SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
```
