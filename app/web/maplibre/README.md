# maplibre-gl-js, zelf gehost

Versie **6.16.0**, onveranderd uit het npm-pakket `maplibre-gl` (`dist/`). De versie
moet gelijk zijn aan `kMapLibreJsVersion` in `maplibre_gl_web` (de `@JS`-bindings
zijn tegen precies die build geschreven): bij een bump van `maplibre_gl` hoort een
bump hier.

Waarom hier en niet van de CDN: de plugin haalt de bibliotheek standaard van
unpkg.com. Dan gaat elke kaartweergave naar buiten, en dat is precies wat dit
project niet wil. `lib/main.dart` wijst `MapLibreMap.webLibrarySource` hierheen.

`maplibre-gl.mjs` start `maplibre-gl-worker.mjs` relatief aan zichzelf, dus die twee
horen naast elkaar. `dist/maplibre-gl-shared.mjs` is in deze versie een leeg bestand dat
door niets wordt geïmporteerd: het staat hier niet. CI controleert dat de versie
hier die van `maplibre_gl_web` is. De webserver moet `.mjs` als
`text/javascript` serveren, anders weigert de browser de module.
