# Licences

The plugin's own code (everything under `src/`) is MIT. Copyright 2026 the mpR contributors.

## Essentia models (the 19 `.onnx` files and their `.json` metadata)

Copyright Music Technology Group, Universitat Pompeu Fabra.
Licence: Creative Commons Attribution-NonCommercial-ShareAlike 4.0 International (CC BY-NC-SA 4.0).
https://creativecommons.org/licenses/by-nc-sa/4.0/

The weights are used here for research. They are not part of the mpR application binary; `setup`
downloads them into the plugin's data folder. Do not use them in a commercial product. Share-alike
applies to adaptations of the weights, not to the MIT code that runs them.

Source: https://essentia.upf.edu/models/ (Discogs-EffNet, Alonso-Jiménez, Serra, Bogdanov, ISMIR 2022).

## S-KEY (`skey.onnx`, `skey.json`)

Code and weights: MIT, Copyright 2019-present Deezer SA (`deezer/skey` @ `918b83d2`, Kong et al., ICASSP 2025).
Self-contained ONNX export (harmonic VQT + ChromaNet ConvNeXt): `musetric/skey-onnx` @ `9d90d2a9ff6679df1d64000f4fa750643f247643` (MIT).

## Beat This!

Code: MIT, Copyright 2024 CPJKU. https://github.com/CPJKU/beat_this
Checkpoint `final0` is the one `beat_this` loads for that name, published at the `CHECKPOINT_URL`
in `beat_this/inference.py`. This plugin stores a verified copy and never downloads it at analysis time.

## DCLAP & RoBERTa tokenizer

Downloaded and SHA-256 verified by `setup` into `data/dclap/` (and cached in the shared blob store):
- `model_epoch_36.onnx` & `model_epoch_36.onnx.data` from AudioMuse-AI-DCLAP (NeptuneHub, v1, commit `d194981f…`): **AGPL-3.0**.
- `clap_text_model.onnx` (LAION CLAP Music text tower): **CC0-1.0** on the Hub card.
- `tokenizer.json` (`FacebookAI/roberta-base` @ `e2da8e2f…`): **MIT**.
- `mutagen` (installed in the isolated plugin venv for optional atomic tag write-back): **GPL-2.0-or-later**.
