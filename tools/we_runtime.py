"""One bounded batch per scene. Input paths are virtual, never extracted."""
import hashlib
import json
import os
import resource
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
os.environ["LW_SHADER_WORKER"] = "1"
import we_build_effects as B
import we_transpile as T


def compile_batch(batch):
    B.WE = "shared"
    B.SHARED_SHADERS = T.SHADERS = "shared/shaders"
    T.virtual_files = batch["files"]
    output = {"variants": {}, "sources": {}, "errors": []}

    def read(rel):
        return T.virtual_files.get("pkg/" + rel.replace("\\", "/"))

    def header(rel):
        return bytes.fromhex(batch.get("headers", {}).get(rel, ""))

    for index, request in enumerate(batch["requests"]):
        name = request["name"]
        sources = {}

        def emit(msl):
            key = "runtime-" + hashlib.sha256(msl.encode()).hexdigest() + ".metal"
            sources[key] = msl
            return key

        try:
            effect = B._parse_json_lenient(read("effects/" + name + "/effect.json"))
            if not 1 <= len(effect["passes"]) <= 32:
                raise ValueError("invalid pass count")
            combos = request["combos"]
            slots = {i: set(row) for i, row in enumerate(request["slots"])}
            result, error, missing = B.build_effect_passes(
                effect, combos, B.combo_key(combos), "pkg/shaders", read,
                tex_reader=header, slots_by_pass=slots, emit=emit,
                pass_overrides=request.get("passCombos", []))
            if error or missing:
                raise ValueError(error or f"missing shader stages: {missing}")
            output["variants"][str(index)] = result["passes"]
            output["sources"].update(sources)
        except Exception as exc:
            output["errors"].append(f"{name}: {str(exc)[:600]}")
    return output


if __name__ == "__main__":
    # Inherited by both compiler tools. The host also limits wall time.
    resource.setrlimit(resource.RLIMIT_CPU, (10, 10))
    resource.setrlimit(resource.RLIMIT_FSIZE, (16 << 20, 16 << 20))
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    with open("input.json", encoding="utf-8") as src:
        batch = json.load(src)
    with open(os.path.join(os.path.dirname(__file__), "shared.json"), encoding="utf-8") as src:
        batch["files"].update(json.load(src))
    result = compile_batch(batch)
    with open("output.json", "w", encoding="utf-8") as dst:
        json.dump(result, dst, allow_nan=False)
