# Standalone Mermaid font

`bb-mermaid-noto-sans-sc.ttf.gz` contains the Regular (400) TrueType instance of
Noto Sans SC 2.004. It preserves the upstream regional glyph set, including the
Latin and Simplified Chinese glyphs used in diagram labels. The standalone Dart
renderer registers this file under a fixed family name. See [OFL.txt](OFL.txt).

Copyright © 2014–2021 Adobe, with Reserved Font Name “Source”.

- [Upstream file at commit `523d033d6cb47f4a80c58a35753646f5c3608a78`](https://github.com/notofonts/noto-cjk/blob/523d033d6cb47f4a80c58a35753646f5c3608a78/Sans/Variable/TTF/Subset/NotoSansSC-VF.ttf)
- SHA-256 of upstream TTF `d68bafcb48a2707749396aa12bbbd833cb70401f3a9a689fd2902c7e0d295964`
- SHA-256 of bundled gzip `1c1181bd13e2ad7e659f3fbeb79d164b1d390ff79b4794bb80117468125ffcab`

The asset was generated with FontTools 4.64.0 and gzip.

```sh
fonttools varLib.instancer NotoSansSC-VF.ttf wght=400 --update-name-table --no-recalc-timestamp -o NotoSansSC-Regular.ttf
gzip -n -9 -c NotoSansSC-Regular.ttf > bb-mermaid-noto-sans-sc.ttf.gz
```

`dart run` resolves the asset from the package. When assembling a standalone
`dart build cli` bundle for use outside the checkout, copy the gzip asset and
its OFL notice into `bundle/bin/` beside the executable. Flutter uses its own
font fallback and does not load this asset.
