"""planR: offline local LLM DJ request interpreter and track curator (protocol 1).

Sets up a local AI DJ named after whichever LLM is configured in `data/config.json`
(or the default `config.json` shipped with the plugin), such as "DJ Spark", "DJ Gemini", or "DJ Qwen".

    plugin.py serve                                    JSON-RPC 2.0 session
    plugin.py setup [--import-from DIR]                provision configured MLX model weights
    plugin.py status                                   ready or not
    plugin.py dj.interpret "<prompt>" [--trace]        extract one set request standalone
"""
from __future__ import annotations

import argparse
import gc
import json
import os
from pathlib import Path
import re
import sys
from typing import Any

_SRC = Path(__file__).resolve().parent
sys.path.insert(0, str(_SRC))
if not (_SRC / "plugin_rpc.py").is_file():
    sys.path.insert(0, str(_SRC.parent.parent / "sdk"))

import artifact  # noqa: E402
import plugin_rpc as rpc  # noqa: E402

PLUGIN_ID = "planr"
PLUGIN_NAME = "planR"
DEFAULT_DISPLAY_NAME = "planR"
VERSION = "1.0.3"
CAPABILITIES = ["dj.interpret", "dj.curate"]

SYSTEM = """Extract a DJ set request. Return one bare JSON object with only these fields:
stages: ordered array of objects with styles (array of strings), moods (array of strings), energy (number from 0 to 1 or null), timing_phrase (verbatim string or null);
excluded_styles: array of strings; vocal_preference: string or null; transition_preference: string or null; allow_repeats: boolean or null; duration_phrase: verbatim string or null; deadline_phrase: verbatim string or null; ending_phrase: the literal spoken words the set must end on, verbatim string or null; ending_choice: duration, deadline, earliest, or null.
Rules:
1. Start a new stage in play order whenever the listener uses sequence words ("into", "then", "transitions to", "followed by", "ending with", "winding down into"). Keep styles joined by "and", "&" or "/" in the same stage.
2. Put genre words (pop, electronic, trance, techno, house, synthwave, trap, hip hop, rap, r&b, metal, rock, ambient, jazz, lo-fi, downtempo, meditation) in `styles`, and mood words (calm, dreamy, dark, uplifting, driving, energetic, warm, chill) in `moods`. Keep qualified subgenres whole ("melodic trap", "dream pop", "dark ambient", "ambient pads"): "dark trap" gives styles ["trap"] and moods ["dark"]; "uplifting trance and melodic trap" gives styles ["trance","melodic trap"] and moods ["uplifting"].
3. Put negated genres ("No rap", "without hip hop or meditation") in `excluded_styles` without "no", e.g. ["rap"]. Copy `vocal_preference`, `transition_preference`, `duration_phrase`, and `deadline_phrase` verbatim. Set `ending_choice` to "earliest", "deadline", "duration", or null. Never invent tracks or measurements.
Example 1: '45 minutes of calm pop into electronic. No rap.'
{"stages":[{"styles":["pop"],"moods":["calm"],"energy":null,"timing_phrase":null},{"styles":["electronic"],"moods":[],"energy":null,"timing_phrase":null}],"excluded_styles":["rap"],"vocal_preference":null,"transition_preference":null,"allow_repeats":null,"duration_phrase":"45 minutes","deadline_phrase":null,"ending_phrase":null,"ending_choice":"duration"}
Example 2: 'Play dark trap into synthwave until midnight, female vocals only, smooth transitions. No meditation.'
{"stages":[{"styles":["trap"],"moods":["dark"],"energy":null,"timing_phrase":null},{"styles":["synthwave"],"moods":[],"energy":null,"timing_phrase":null}],"excluded_styles":["meditation"],"vocal_preference":"female vocals only","transition_preference":"smooth transitions","allow_repeats":null,"duration_phrase":null,"deadline_phrase":"until midnight","ending_phrase":null,"ending_choice":"deadline"}"""

CURATE_SYSTEM = """You are an expert DJ selecting tracks from a numbered candidate list for ONE specific stage of a DJ set.
Each candidate line shows: ID | Genre & style description | BPM | Camelot key | Energy (0%=very low, 50%=medium, 95%=peak) | Vocals | Length | [QUEUED] if in the listener's queue.
Rules:
1. Judge ONLY against THIS stage's `styles`, `moods`, `target_energy`, and `avoid` list. Put matching candidate integer IDs into `selected_ids`, ordered from best fit (genre + mood + closeness to `target_energy`) to good fit. Pick 8-12 tracks when available.
2. Recognize subgenre tags: Dream Pop, Synthpop, Electropop, Pop Ballad, and Ambient Pop fit "pop"; Trance, Synthwave, House, Techno, EDM, and Ambient fit "electronic"; tracks tagged "Hip-Hop / Melodic Trap", "Hip-Hop / Dream Trap", or "Hip-Hop / Shoegaze dream trap" fit "trap", "melodic trap", and "dream trap".
3. Put candidates that clash with THIS stage or match `avoid` into `rejected_ids` (e.g. reject Rap, Meditative/Meditation, and off-stage genres even if marked [QUEUED]; only reject Hip-Hop/Trap when neither trap nor hip-hop is requested in this stage).
Return one bare JSON object with integer IDs only and no markdown:
{"selected_ids":[1,2,3],"rejected_ids":[4,5]}"""


def _data_dir() -> Path:
    home = Path(os.environ.get("PLUGIN_HOME", _SRC.parent))
    return Path(os.environ.get("PLUGIN_DATA", home / "data")).expanduser().resolve()


def resolve_display_name(data: Path) -> str:
    """Resolve user-facing DJ name (e.g. 'DJ Spark', 'DJ Gemini', 'DJ Qwen') from config."""
    for candidate in (data / "config.json", _SRC.parent / "config.json"):
        if not candidate.is_file():
            continue
        try:
            cfg = json.loads(candidate.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            continue
        if isinstance(cfg, dict):
            explicit = cfg.get("display_name")
            if isinstance(explicit, str) and explicit.strip() and explicit.strip().lower() != PLUGIN_NAME.lower():
                return explicit.strip()
            llm = cfg.get("llm_name")
            if isinstance(llm, str) and llm.strip():
                name = llm.strip()
                return name if name.lower().startswith("dj ") else f"DJ {name}"
    return DEFAULT_DISPLAY_NAME


def _clean_single_line(text: str, limit: int = 72) -> str:
    return " ".join(text.split())[:limit]


def _parse_curate_reply(raw: str, max_id: int) -> tuple[list[int], list[int]]:
    selected_raw: list[Any] = []
    rejected_raw: list[Any] = []
    try:
        parsed = json.loads(raw)
        if isinstance(parsed, dict):
            selected_raw = list(parsed.get("selected_ids") or [])
            rejected_raw = list(parsed.get("rejected_ids") or [])
    except json.JSONDecodeError:
        sel_match = re.search(r'"selected_ids"\s*:\s*\[([^\]]*)\]', raw)
        rej_match = re.search(r'"rejected_ids"\s*:\s*\[([^\]]*)\]', raw)
        if sel_match:
            selected_raw = [int(x) for x in re.findall(r"\d+", sel_match.group(1))]
        if rej_match:
            rejected_raw = [int(x) for x in re.findall(r"\d+", rej_match.group(1))]

    seen_sel: set[int] = set()
    selected: list[int] = []
    for item in selected_raw:
        if isinstance(item, int) and 1 <= item <= max_id and item not in seen_sel:
            seen_sel.add(item)
            selected.append(item)

    seen_rej: set[int] = set()
    rejected: list[int] = []
    for item in rejected_raw:
        if isinstance(item, int) and 1 <= item <= max_id and item not in seen_sel and item not in seen_rej:
            seen_rej.add(item)
            rejected.append(item)
    return selected, rejected


class _Engine:
    """Lazy, single-load MLX inference engine with explicit unload."""

    def __init__(self) -> None:
        self._model: Any = None
        self._tokenizer: Any = None
        self._sampler: Any = None

    def ensure_loaded(self, data: Path) -> None:
        if self._model is not None:
            return
        artifact.require_ready(data)
        from mlx_lm.sample_utils import make_sampler
        from spark_mlx_llm import load

        self._model, self._tokenizer = load(str(artifact.model_dir(data)), w8_qmv_backend="native")
        self._sampler = make_sampler(temp=0.0, top_p=1.0, top_k=0, min_p=0.0)

    def unload(self) -> None:
        self._model = None
        self._tokenizer = None
        self._sampler = None
        gc.collect()
        try:
            import mlx.core as mx
            mx.clear_cache()
        except Exception:  # noqa: BLE001
            pass

    def interpret(self, data: Path, text: str, *, trace: bool = False) -> dict[str, Any]:
        self.ensure_loaded(data)
        from spark_mlx_llm import generate

        messages = [{"role": "system", "content": SYSTEM}, {"role": "user", "content": text}]
        prompt = self._tokenizer.apply_chat_template(
            messages, tokenize=False, add_generation_prompt=True, enable_thinking=False
        )
        raw = generate(self._model, self._tokenizer, prompt=prompt, max_tokens=512, sampler=self._sampler)
        try:
            result = json.loads(raw)
        except json.JSONDecodeError as exc:
            raise rpc.PluginError(rpc.JOB_FAILED, f"Model returned invalid JSON: {raw[:400]}") from exc
        if not isinstance(result, dict):
            raise rpc.PluginError(rpc.JOB_FAILED, "Model returned something other than a JSON object")
        result["schema"] = "dj.interpret/1"
        result["model"] = artifact.MODEL_NAME
        if trace:
            result["_trace"] = {"system": SYSTEM, "user": text, "prompt": prompt, "reply": raw}
        return result

    def curate(self, data: Path, params: dict[str, Any], *, trace: bool = False) -> dict[str, Any]:
        self.ensure_loaded(data)
        from spark_mlx_llm import generate

        stage = params.get("stage") if isinstance(params.get("stage"), dict) else {}
        candidates = params.get("candidates") if isinstance(params.get("candidates"), list) else []
        if not candidates:
            return {"schema": "dj.curate/1", "model": artifact.MODEL_NAME, "selected_ids": [], "rejected_ids": []}

        lines: list[str] = []
        for idx, raw_cand in enumerate(candidates, 1):
            c = raw_cand if isinstance(raw_cand, dict) else {}
            q_tag = " [QUEUED]" if c.get("queued") else ""
            desc = _clean_single_line(str(c.get("desc") or "untagged"), 72)
            bpm = c.get("bpm") or "?"
            key = _clean_single_line(str(c.get("key") or "?"), 6)
            energy = c.get("energy_pct") if c.get("energy_pct") is not None else "?"
            vocal = _clean_single_line(str(c.get("vocal") or "?"), 12)
            secs = c.get("seconds") or 0
            lines.append(f"{idx}{q_tag} | {desc} | {bpm}BPM | {key} | E={energy}% | {vocal} | {secs}s")

        s_idx = int(stage.get("index", 1))
        s_tot = int(stage.get("total", 1))
        styles = stage.get("styles") or []
        moods = stage.get("moods") or []
        target_e = stage.get("target_energy_pct")
        avoid = stage.get("avoid") or []
        e_hint = f", target_energy={target_e}%" if target_e is not None else ""
        user_msg = (
            f"Stage {s_idx} of {s_tot}: styles={styles}, moods={moods}{e_hint}, avoid={avoid}\n"
            f"Candidates:\n" + "\n".join(lines)
        )
        messages = [{"role": "system", "content": CURATE_SYSTEM}, {"role": "user", "content": user_msg}]
        prompt = self._tokenizer.apply_chat_template(
            messages, tokenize=False, add_generation_prompt=True, enable_thinking=False
        )
        raw = generate(self._model, self._tokenizer, prompt=prompt, max_tokens=280, sampler=self._sampler)
        selected, rejected = _parse_curate_reply(raw, len(candidates))
        out: dict[str, Any] = {
            "schema": "dj.curate/1",
            "model": artifact.MODEL_NAME,
            "selected_ids": selected,
            "rejected_ids": rejected,
        }
        if trace:
            out["_trace"] = {"system": CURATE_SYSTEM, "user": user_msg, "prompt": prompt, "reply": raw}
        return out


def main() -> int:
    proto = rpc.claim_stdout()
    parser = argparse.ArgumentParser(prog=PLUGIN_NAME)
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("serve")
    sub.add_parser("status")
    p_setup = sub.add_parser("setup")
    p_setup.add_argument("--import-from", default=None)
    p_interp = sub.add_parser("dj.interpret")
    p_interp.add_argument("text")
    p_interp.add_argument("--trace", action="store_true")
    args = parser.parse_args()

    data = _data_dir()
    display_name = resolve_display_name(data)
    engine = _Engine()

    def setup(params: dict, job: rpc.Job) -> dict:
        source = params.get("import_from")
        return artifact.setup(data, job, Path(source).expanduser().resolve() if source else None)

    def status(_params: dict, _job: rpc.Job) -> dict:
        return artifact.status(data)

    def load_handler(_params: dict, job: rpc.Job) -> dict:
        job.progress("load", None, f"Loading {artifact.MODEL_NAME}")
        engine.ensure_loaded(data)
        return {"loaded": True, "model": artifact.MODEL_NAME}

    def unload_handler(_params: dict, _job: rpc.Job) -> dict:
        engine.unload()
        return {"loaded": False}

    def interpret_handler(params: dict, job: rpc.Job) -> dict:
        text = params.get("text")
        if not isinstance(text, str) or not text.strip():
            raise rpc.PluginError(rpc.INVALID_PARAMS, "Description is empty")
        job.check()
        job.progress("interpret", None, f"Reading request with {display_name}")
        return engine.interpret(data, text, trace=bool(params.get("trace", False)))

    def curate_handler(params: dict, job: rpc.Job) -> dict:
        job.check()
        job.progress("curate", None, f"Selecting tracks with {display_name}")
        return engine.curate(data, params, trace=bool(params.get("trace", False)))

    def shutdown(_params: dict, _job: rpc.Job) -> dict:
        engine.unload()
        return {}

    if args.command == "serve":
        info = {
            "id": PLUGIN_ID, "name": PLUGIN_NAME, "display_name": display_name,
            "version": VERSION, "capabilities": CAPABILITIES, "models": artifact.MODELS,
        }
        return rpc.Server(proto, info, {
            "setup": setup, "status": status, "load": load_handler,
            "unload": unload_handler,
            "dj.interpret": interpret_handler,
            "dj.curate": curate_handler,
            "shutdown": shutdown,
        }).run()
    if args.command == "status":
        state = artifact.status(data)
        proto.write(json.dumps(state) + "\n")
        return 0 if state["ready"] else 1
    if args.command == "setup":
        return rpc.run_once(proto, setup, {"import_from": args.import_from})
    return rpc.run_once(proto, interpret_handler, {"text": args.text, "trace": args.trace})


if __name__ == "__main__":
    sys.exit(main())
