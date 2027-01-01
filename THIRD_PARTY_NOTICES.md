# Third-party notices

## libusb 1.0.30 — LGPL-2.1-or-later

PixyConsole dynamically loads libusb as a separate shared library. libusb is
copyrighted by its upstream authors and remains licensed under the GNU Lesser
General Public License, version 2.1 or (at your option) any later version.

- Upstream: https://github.com/libusb/libusb
- Exact source: https://github.com/libusb/libusb/releases/download/v1.0.30/libusb-1.0.30.tar.bz2
- SHA-256: `fea36f34f9156400209595e300840767ab1a385ede1dc7ee893015aea9c6dbaf`

The distributed app includes the unmodified corresponding source archive,
COPYING, AUTHORS and NOTICE.txt in
`PixyConsole.app/Contents/Resources/ThirdParty/libusb/`.
The shared library is in `PixyConsole.app/Contents/Frameworks/libusb-1.0.0.dylib`.
You may modify and rebuild the library from its included source, replace it
with an ABI-compatible shared library, and re-sign your local copy of the
app and library, or rebuild the app from this repository. Nothing in
PixyConsole's license restricts modification for your own use or reverse
engineering for debugging such modifications.

## Protocol research acknowledgements

The following open-source projects provided useful public protocol references.
Their MIT notices are reproduced here to preserve attribution, including for
any adapted portions.

### [emeet-cli](https://github.com/dheldt/emeet-cli)

```text
MIT License

Copyright (c) 2026 Daniel Heldt

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

### [pixy-control](https://github.com/aronpc/pixy-control)

```text
MIT License

Copyright (c) 2026 Aron Peyroteo

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

### [emeet-pixyd](https://github.com/LarsArtmann/emeet-pixyd)

```text
MIT License

Copyright (c) 2026 Lars Artmann

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

Additional protocol reference: [Linux PIXY protocol capture](https://gist.github.com/branzo/de238cfe001fa4a834ca21ac43dca580). The [PixyPilot HID reference](https://github.com/Romonaga/PixyPilot/blob/main/docs/EMEET_PIXY_HID_REFERENCE.md) independently documents the native flip protocol and app-local 90-degree rotation.

The adaptive tracking filter is based on the [1€ Filter](https://gery.casiez.net/1euro/) by Géry Casiez, Nicolas Roussel, and Daniel Vogel (CHI 2012).

Apple system frameworks are provided by macOS, not distributed with PixyConsole.
EMEET and PIXY identify compatible products; no affiliation or endorsement is
implied and no third-party trademark rights are granted.
