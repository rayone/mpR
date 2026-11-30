"""Pinned Essentia ONNX, Beat This! final0, and DCLAP artifacts for analyzeR.

Uses the shared Cargo-style content-addressed blob store (`artifact_store.py`) so
existing Essentia, Beat This!, and DCLAP weights on this Mac are reused with zero
redownload and zero duplicate disk blocks.
"""
from __future__ import annotations

from pathlib import Path

from artifact_store import ensure_artifact, verify_marker, write_marker
from plugin_rpc import NOT_SET_UP, Job, PluginError

BACKBONE = "discogs-effnet-bsdynamic-1"
HEADS = (
    "approachability_regression-discogs-effnet-1",
    "engagement_regression-discogs-effnet-1",
    "danceability-discogs-effnet-1",
    "mtg_jamendo_genre-discogs-effnet-1",
    "mtg_jamendo_moodtheme-discogs-effnet-1",
    "mtt-discogs-effnet-1",
    "mood_aggressive-discogs-effnet-1",
    "mood_happy-discogs-effnet-1",
    "mood_party-discogs-effnet-1",
    "mood_relaxed-discogs-effnet-1",
    "mood_sad-discogs-effnet-1",
    "voice_instrumental-discogs-effnet-1",
    "gender-discogs-effnet-1",
    "mtg_jamendo_instrument-discogs-effnet-1",
    "mood_acoustic-discogs-effnet-1",
    "mood_electronic-discogs-effnet-1",
    "timbre-discogs-effnet-1",
    "tonal_atonal-discogs-effnet-1",
)
SKEY = "skey"
MODEL_NAMES = (BACKBONE, *HEADS, SKEY)

_EFFNET = "https://essentia.upf.edu/models"
_HEAD = f"{_EFFNET}/classification-heads"
_SKEY_HF = "https://huggingface.co/musetric/skey-onnx/resolve/9d90d2a9ff6679df1d64000f4fa750643f247643"
FILES: dict[str, tuple[str, int, str]] = {
    "discogs-effnet-bsdynamic-1.onnx": (
        f"{_EFFNET}/feature-extractors/discogs-effnet/discogs-effnet-bsdynamic-1.onnx",
        18_027_718, "a280825b334797cf677939db8cd5762c0392aedd0ca6415dbc1cd083f045e43c"),
    "discogs-effnet-bsdynamic-1.json": (
        f"{_EFFNET}/feature-extractors/discogs-effnet/discogs-effnet-bsdynamic-1.json",
        14_986, "a2e85b2e7372d5f8e0f35bdd6aeae1139f101087d183d0b2fb60b0ea0f01a0ff"),
    "approachability_regression-discogs-effnet-1.onnx": (
        f"{_HEAD}/approachability/approachability_regression-discogs-effnet-1.onnx",
        513_637, "f783b17ee994394f30f27d05ccd3fb845e589d107802e55e0b9cf1ea041ec894"),
    "approachability_regression-discogs-effnet-1.json": (
        f"{_HEAD}/approachability/approachability_regression-discogs-effnet-1.json",
        2_013, "39c033e4af6d4f543be420b92e17c8aa3feffe70a88caf2b152d91731320b73f"),
    "engagement_regression-discogs-effnet-1.onnx": (
        f"{_HEAD}/engagement/engagement_regression-discogs-effnet-1.onnx",
        513_626, "9551a6c162c9803aef5ce4e4d29a2e4fae99b5bfdc95dae9dd8fe5335e0fb567"),
    "engagement_regression-discogs-effnet-1.json": (
        f"{_HEAD}/engagement/engagement_regression-discogs-effnet-1.json",
        1_988, "6dc6f93a5c023f74bcb4ba38297bf9a4fd9e106d2dd1f913b880ed87fcfbd958"),
    "danceability-discogs-effnet-1.onnx": (
        f"{_HEAD}/danceability/danceability-discogs-effnet-1.onnx",
        514_101, "9ce9b8c44f1dd5df5ffc124e5d41d67acf254232c1b90c7e057e079ab7cead73"),
    "danceability-discogs-effnet-1.json": (
        f"{_HEAD}/danceability/danceability-discogs-effnet-1.json",
        1_989, "589e61dc05f0d7935be4b5fa7ab4341e5dc7cfecc6898f83503558564790cd75"),
    "mtg_jamendo_genre-discogs-effnet-1.onnx": (
        f"{_HEAD}/mtg_jamendo_genre/mtg_jamendo_genre-discogs-effnet-1.onnx",
        2_802_925, "637acf45315191a2c9a87d5977d48f02da6fc823192fe794a1537c55e7c7ce6a"),
    "mtg_jamendo_genre-discogs-effnet-1.json": (
        f"{_HEAD}/mtg_jamendo_genre/mtg_jamendo_genre-discogs-effnet-1.json",
        4_267, "b0ae89110ddbdba5ed3ad375910b1cffc738436fbb4138ac4c2801b48fc5ec59"),
    "mtg_jamendo_moodtheme-discogs-effnet-1.onnx": (
        f"{_HEAD}/mtg_jamendo_moodtheme/mtg_jamendo_moodtheme-discogs-effnet-1.onnx",
        2_739_322, "7d6270acaa5f4bba4b115a0d6849aca05ed6bd153dcb6d9da4f6ab9f99ef10ff"),
    "mtg_jamendo_moodtheme-discogs-effnet-1.json": (
        f"{_HEAD}/mtg_jamendo_moodtheme/mtg_jamendo_moodtheme-discogs-effnet-1.json",
        3_646, "d62cd90263e4d613fa7fcce7a831e339450394794af63685f96e065c1a896ab0"),
    "mtt-discogs-effnet-1.onnx": (
        f"{_HEAD}/mtt/mtt-discogs-effnet-1.onnx",
        2_726_973, "345fda1433f2bc46ee64c6adf0f21ffed95119172d98378a5a8301a023e25ace"),
    "mtt-discogs-effnet-1.json": (
        f"{_HEAD}/mtt/mtt-discogs-effnet-1.json",
        3_462, "c1b2d7df2f6b1456bdb3901d82caf941d0f9c0b606f1e3801199a915c73b8f5c"),
    "mood_aggressive-discogs-effnet-1.onnx": (
        f"{_HEAD}/mood_aggressive/mood_aggressive-discogs-effnet-1.onnx",
        514_107, "de36550b5d1660791ad732ed6de6ebfdc3e65dcf50b928b2578ddf103dbfb400"),
    "mood_aggressive-discogs-effnet-1.json": (
        f"{_HEAD}/mood_aggressive/mood_aggressive-discogs-effnet-1.json",
        2_386, "81773e95d78db1b93283d73b2d06344d1ff79685b57d9428a40d47fdfcf537b8"),
    "mood_happy-discogs-effnet-1.onnx": (
        f"{_HEAD}/mood_happy/mood_happy-discogs-effnet-1.onnx",
        514_097, "0ca322819ef137b4b87e9866bffe7370a630e6f1165184ec106326cef6f81e06"),
    "mood_happy-discogs-effnet-1.json": (
        f"{_HEAD}/mood_happy/mood_happy-discogs-effnet-1.json",
        2_350, "ed4601bc396b23367d29cf45aa327366cdfdbd3e2baeb7a3f7893237f1ffd9e6"),
    "mood_party-discogs-effnet-1.onnx": (
        f"{_HEAD}/mood_party/mood_party-discogs-effnet-1.onnx",
        514_097, "c50ac2106ec2f209dd04ad48756582df0e3f3512235310d1a4a3fcc453745f04"),
    "mood_party-discogs-effnet-1.json": (
        f"{_HEAD}/mood_party/mood_party-discogs-effnet-1.json",
        2_350, "a7f15c6e05db7c3e9226646a87162ebb9cc00aea8bdbbc910aedafa7f4a8fdfb"),
    "mood_relaxed-discogs-effnet-1.onnx": (
        f"{_HEAD}/mood_relaxed/mood_relaxed-discogs-effnet-1.onnx",
        514_101, "8ba6515a1e5943a72b3b475e3a25fc7a2ff04142c3eaa6aa0716fca371efdfff"),
    "mood_relaxed-discogs-effnet-1.json": (
        f"{_HEAD}/mood_relaxed/mood_relaxed-discogs-effnet-1.json",
        2_364, "86c0fe1c2c6d49bf08537bc2d3a602204feaede011ed119c1fc6c36270f60e6a"),
    "mood_sad-discogs-effnet-1.onnx": (
        f"{_HEAD}/mood_sad/mood_sad-discogs-effnet-1.onnx",
        514_093, "1a50d11c23181bdfdeabc7d6032a2dad829dfc19c3776d2ee57ef1724cb08805"),
    "mood_sad-discogs-effnet-1.json": (
        f"{_HEAD}/mood_sad/mood_sad-discogs-effnet-1.json",
        2_334, "7f2c00099ad8255af33e43ab77d1ac2c86a1dd9f46d3e5ea2a9a52246f5033d9"),
    "voice_instrumental-discogs-effnet-1.onnx": (
        f"{_HEAD}/voice_instrumental/voice_instrumental-discogs-effnet-1.onnx",
        514_114, "20155e4c439714b0c45c08644b73c8e12d9dccb173bd4ab9934bf1e5aee837ca"),
    "voice_instrumental-discogs-effnet-1.json": (
        f"{_HEAD}/voice_instrumental/voice_instrumental-discogs-effnet-1.json",
        2_013, "43ac2c3b055dfaed20f6232e0f10636c287f1c5a6e5bd02c5585860031964c8f"),
    "gender-discogs-effnet-1.onnx": (
        f"{_HEAD}/gender/gender-discogs-effnet-1.onnx",
        514_089, "e3e865d4bf36d4817f32ddab9452b2729f9e33a4d068d1c44ea44972a7999e91"),
    "gender-discogs-effnet-1.json": (
        f"{_HEAD}/gender/gender-discogs-effnet-1.json",
        1_965, "fbb8a621c6f2d40d702f229e949952983d3c59fffe4b66f3cc7dded7a340c8be"),
    "mtg_jamendo_instrument-discogs-effnet-1.onnx": (
        f"{_HEAD}/mtg_jamendo_instrument/mtg_jamendo_instrument-discogs-effnet-1.onnx",
        2_706_492, "9ae2d9e763d66bd8eed654d1ac3aa171e6539cb8a0e11f3dcd53df1428980802"),
    "mtg_jamendo_instrument-discogs-effnet-1.json": (
        f"{_HEAD}/mtg_jamendo_instrument/mtg_jamendo_instrument-discogs-effnet-1.json",
        3_382, "7d02204c6451b5615e2968ec6364bbae3b915c886e608f05f00d3a38dc5177c4"),
    "mood_acoustic-discogs-effnet-1.onnx": (
        f"{_HEAD}/mood_acoustic/mood_acoustic-discogs-effnet-1.onnx",
        514_103, "56b02abf772b9c1cf528e4d6521d6e09515cedccce47895ee5de8de33fbdf848"),
    "mood_acoustic-discogs-effnet-1.json": (
        f"{_HEAD}/mood_acoustic/mood_acoustic-discogs-effnet-1.json",
        2_380, "45f61055d1d87d5e7f8a413b06b57eca20c3af1a23cf8912e0d916422e5207e1"),
    "mood_electronic-discogs-effnet-1.onnx": (
        f"{_HEAD}/mood_electronic/mood_electronic-discogs-effnet-1.onnx",
        514_107, "4cc09140d5b078cf39e55975a23cba813e6bd4014092b78e8c415fa32a382149"),
    "mood_electronic-discogs-effnet-1.json": (
        f"{_HEAD}/mood_electronic/mood_electronic-discogs-effnet-1.json",
        2_394, "150c21220b7f383868b60e495163498dbabfc4f73d4d1804f525ef352f2897b9"),
    "timbre-discogs-effnet-1.onnx": (
        f"{_HEAD}/timbre/timbre-discogs-effnet-1.onnx",
        513_429, "3fbeacb0006b6ca3445b8696dcd5d89917a608ab29074f935dfa68816b23b44e"),
    "timbre-discogs-effnet-1.json": (
        f"{_HEAD}/timbre/timbre-discogs-effnet-1.json",
        1_980, "7bc71d932b4bd1254de9941d169c3b5b6daf5aaec7b3eeb6787b87f395b6d053"),
    "tonal_atonal-discogs-effnet-1.onnx": (
        f"{_HEAD}/tonal_atonal/tonal_atonal-discogs-effnet-1.onnx",
        514_101, "39b9f73c23bec24c911cdb1370ae7b1aa387e69c97e256e83360b5560fd5f356"),
    "tonal_atonal-discogs-effnet-1.json": (
        f"{_HEAD}/tonal_atonal/tonal_atonal-discogs-effnet-1.json",
        1_981, "b43a696184cefba15d8ce1224aab9abdaa0027aebd1f08b76c27ccf3627bf2a2"),
    "skey.onnx": (
        f"{_SKEY_HF}/skey.onnx",
        338_482, "5113c1378c1007c8559fcb767593366ba9794397b060535eb80a113db50530fc"),
    "skey.json": (
        f"{_SKEY_HF}/config.json",
        712, "20be1e139e1b05dea4bae2e2dde717d593c10c30bb38b300aeedc6693be88a52"),
    "beat_this-final0.ckpt": (
        "https://cloud.cp.jku.at/public.php/dav/files/7ik4RrBKTS273gp/final0.ckpt",
        81_058_141, "8c328b45f59d8dd3dff219253ff6a8d6482be57d0133a29140e2febbf8eb8331"),
}

_DCLAP_RELEASE = "https://github.com/NeptuneHub/AudioMuse-AI-DCLAP/releases/download/v1/"
_ROBERTA_TOK = "https://huggingface.co/FacebookAI/roberta-base/resolve/e2da8e2f811d1448a5b465c236feacd80ffbac7b/tokenizer.json"
DCLAP_FILES: dict[str, tuple[str, int, str]] = {
    "model_epoch_36.onnx": (
        f"{_DCLAP_RELEASE}model_epoch_36.onnx",
        1_243_778, "17860403f8fc90aff8ac0632a0741eb5e58d8c0b0ad2fce5ced967274b0ea971"),
    "model_epoch_36.onnx.data": (
        f"{_DCLAP_RELEASE}model_epoch_36.onnx.data",
        21_168_128, "2a735b23c2aad7b12d9ffc85334cebcc659c07696d2ff60e2e378da28b6df657"),
    "clap_text_model.onnx": (
        f"{_DCLAP_RELEASE}clap_text_model.onnx",
        501_445_503, "200d48f3905ff1f272af5006dd9851f94071a7dde4eafd9c07bc09c5ac65a714"),
    "tokenizer.json": (
        _ROBERTA_TOK,
        1_355_863, "847bbeab6174d66a88898f729d52fa8d355fafe1bea101cf960dd404581df70e"),
}

MARKER = "verified.json"
MODELS = [
    {"repo": "essentia.upf.edu/models", "revision": "discogs-effnet-1",
     "bytes": sum(size for name, (_, size, _) in FILES.items() if name not in ("beat_this-final0.ckpt", "skey.onnx", "skey.json"))},
    {"repo": "musetric/skey-onnx", "revision": "9d90d2a9ff6679df1d64000f4fa750643f247643",
     "bytes": FILES["skey.onnx"][1] + FILES["skey.json"][1]},
    {"repo": "CPJKU/beat_this", "revision": "final0", "bytes": FILES["beat_this-final0.ckpt"][1]},
    {"repo": "NeptuneHub/AudioMuse-AI-DCLAP", "revision": "v1",
     "bytes": sum(size for name, (_, size, _) in DCLAP_FILES.items() if name != "tokenizer.json")},
    {"repo": "FacebookAI/roberta-base", "revision": "e2da8e2f811d1448a5b465c236feacd80ffbac7b",
     "bytes": DCLAP_FILES["tokenizer.json"][1]},
]


def models_dir(data: Path) -> Path:
    return data / "models"


def dclap_dir(data: Path) -> Path:
    return data / "dclap"


def _all_rel_paths() -> list[str]:
    return [f"models/{n}" for n in FILES] + [f"dclap/{n}" for n in DCLAP_FILES]


def status(data: Path) -> dict:
    """Ready once setup has verified every EffNet, Beat This!, and DCLAP artifact."""
    missing = verify_marker(data, _all_rel_paths(), MARKER)
    ready = not missing
    return {
        "ready": ready,
        "missing": missing,
        "data": str(data),
        "dclap_ready": all(not m.startswith("dclap/") for m in missing),
        "message": "analyzeR is ready" if ready else "analyzeR weights are not set up",
    }


def require_ready(data: Path) -> None:
    if not status(data)["ready"]:
        raise PluginError(NOT_SET_UP, "analyzeR weights are not set up")


def _search_roots(data: Path, import_from: Path | None) -> list[Path]:
    roots: list[Path] = []
    if import_from is not None:
        roots.append(import_from)
    app_support_parent = Path.home() / "Library" / "Application Support"
    app_support = app_support_parent / "mpR"
    candidates: list[Path] = [
        data.parent.parent / "mpr-analysis" / "data",
        app_support / "plugins" / "mpr-analysis" / "data",
        app_support / "models" / "essentia",
        app_support / "models" / "dclap",
    ]
    if app_support_parent.is_dir():
        for backup in sorted(app_support_parent.glob("mpR.backup-*"), reverse=True):
            if backup.is_dir():
                candidates.extend([
                    backup / "plugins" / "analyzer" / "data",
                    backup / "plugins" / "mpr-analysis" / "data",
                    backup / "models" / "essentia",
                    backup / "models" / "dclap",
                ])
    for legacy in candidates:
        if legacy.is_dir() and legacy not in roots:
            roots.append(legacy)
    return roots


def _candidates(name: str, subdir: str, roots: list[Path]) -> list[Path]:
    aliases = [name]
    if name == "beat_this-final0.ckpt":
        aliases.append("final0.ckpt")
    out: list[Path] = []
    for root in roots:
        for alias in aliases:
            out.append(root / alias)
            out.append(root / subdir / alias)
    return out


def setup(data: Path, job: Job, import_from: Path | None = None) -> dict:
    """Verify or fetch every pinned EffNet, Beat This!, and DCLAP file into data/."""
    models_dir(data).mkdir(parents=True, exist_ok=True)
    dclap_dir(data).mkdir(parents=True, exist_ok=True)
    roots = _search_roots(data, import_from)
    entries = [(models_dir(data) / n, "models", n, spec) for n, spec in FILES.items()] + [
        (dclap_dir(data) / n, "dclap", n, spec) for n, spec in DCLAP_FILES.items()
    ]
    total = len(entries)
    for idx, (target, subdir, name, (url, size, digest)) in enumerate(entries):
        job.check()
        job.progress("download", idx / total, f"verify {name}")
        ensure_artifact(
            url, target, data_dir=data, size=size, sha256=digest,
            search_paths=_candidates(name, subdir, roots), job=job, user_agent="analyzeR/2",
        )
    write_marker(data, _all_rel_paths(), MARKER)
    job.progress("download", 1.0, "done")
    return status(data)
