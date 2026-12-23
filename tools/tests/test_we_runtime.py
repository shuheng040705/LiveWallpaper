import json
import os
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import we_transpile as translator
import we_build_effects as builder
import we_coverage_scan as coverage


class RuntimeTranslatorTests(unittest.TestCase):
    def test_declarations_in_comments_do_not_shadow_inputs(self):
        for comment in ["// vec2 uv = uv;", "/* vec2 uv = uv; */"]:
            shader = f"varying vec2 uv;\nvoid main() {{\n{comment}\nfloat x = uv.x;\n}}"
            self.assertEqual(shader, translator._rename_main_locals_shadowing_varyings(shader))

    def test_ordered_macro_override(self):
        result = translator.allow_macro_redefinition("#define SCALE 2\n#define SCALE 3")
        self.assertEqual(result, "#define SCALE 2\n#undef SCALE\n#define SCALE 3")

    def test_virtual_includes_never_read_from_host(self):
        with patch.object(translator, "virtual_files", {"pkg/shaders/a.h": "float a;"}):
            with patch("builtins.open", side_effect=AssertionError("host access")):
                self.assertIn("float a;", translator.inline_includes('#include "a.h"', search_dirs=["pkg/shaders"]))
                with self.assertRaises(ValueError):
                    translator.inline_includes('#include "/etc/hosts"')
                with self.assertRaises(ValueError):
                    translator.inline_includes('#include "../untrusted.h"')

    def test_runtime_rejects_unbindable_resources_before_metal(self):
        with patch.object(translator, "virtual_files", {}), patch.object(builder, "_run_compiler") as run:
            run.return_value.returncode = 0
            for resource in ({"ssbos": [{"name": "storage"}]}, {"textures": [{"type": "samplerCube"}]},
                             {"textures": [{"type": "sampler2D", "array": [3]}]},
                             {"ubos": [{"name": "_Globals", "block_size": 65537}]}):
                with self.subTest(resource=resource):
                    run.return_value.stdout = json.dumps(resource)
                    with self.assertRaises(ValueError):
                        builder.reflect("test.spv")
            run.return_value.stdout = json.dumps({"textures": [{"type": "sampler2D"}]})
            self.assertEqual(builder.reflect("test.spv"), [])

    def test_malformed_effect_does_not_poison_the_next_variant(self):
        with patch.dict(os.environ), patch.object(translator, "virtual_files", None), \
                patch.object(translator, "SHADERS"), patch.object(builder, "WE"), \
                patch.object(builder, "SHARED_SHADERS"):
            import we_runtime
            batch = {
                "files": {
                    "pkg/effects/bad/effect.json": '{"passes":[{"shader":"missing"}]}',
                    "pkg/effects/ok/effect.json": '{"passes":[{"material":"materials/ok.json"}]}',
                    "pkg/materials/ok.json": '{"passes":[{"shader":"demo","textures":[null,"mask"]}]}',
                    "pkg/shaders/demo.vert": "void main(){}",
                    "pkg/shaders/demo.frag": "void main(){}",
                },
                "requests": [dict(name=n, combos={}, slots=[[2]]) for n in ("bad", "ok")],
            }
            def stage(directory, base, kind, *args, **kwargs):
                if base == "missing":
                    return None
                self.assertEqual(kwargs["bound_slots"], {1, 2})
                return kind, [], [], 0
            with patch.object(builder, "transpile_stage", side_effect=stage):
                result = we_runtime.compile_batch(batch)
            self.assertEqual(list(result["variants"]), ["1"])
            self.assertIn("missing shader stages", result["errors"][0])
            self.assertEqual(result["variants"]["1"][0]["materialTextures"], [None, "mask"])
            self.assertEqual(len(result["sources"]), 2)
            json.dumps(result, allow_nan=False)

    def test_static_coverage_counts_bare_package_effects(self):
        self.assertEqual(coverage.gaps_for_pkg({"custom": set()}, {}, {}), (["custom"], []))


@unittest.skipUnless(os.getenv("WE_TEST_APP"), "set WE_TEST_APP to a built LiveWallpaper.app")
class PackagedShaderTests(unittest.TestCase):
    def test_source_update_and_failure_isolation(self):
        import tempfile
        import subprocess
        exe = Path(os.environ["WE_TEST_APP"]).resolve() / "Contents/MacOS/LiveWallpaper"
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp) / "fixture"
            folder.mkdir()
            (folder / "project.json").write_text('{"type":"scene","file":"scene.json","title":"Test"}')
            (folder / "shaders").mkdir()
            objects = []
            for index, name in enumerate(("test_one", "test_two")):
                definition = "effects/" + name + "/effect.json"
                objects.append(dict(id=index + 1, name=name, solid=True, image="models/util/solidlayer.json",
                                    origin=f"{16 + 32 * index} 16 0", size="32 32", scale="1 1 1",
                                    effects=[dict(file=definition, passes=[{}])]))
                (folder / definition).parent.mkdir(parents=True)
                (folder / definition).write_text(json.dumps(dict(passes=[dict(shader=name)])))
                (folder / "shaders" / (name + ".vert")).write_text("""
                    attribute vec3 a_Position;
                    attribute vec2 a_TexCoord;
                    void main() { gl_Position = vec4(a_Position, 1.0); }
                """)
            scene = dict(objects=objects, general=dict(orthogonalprojection=dict(width=64, height=32)))
            (folder / "scene.json").write_text(json.dumps(scene))
            (folder / "shaders/test_two.frag").write_text("void main() { gl_FragColor = vec4(0.,0.,1.,1.); }")

            def run(source):
                (folder / "shaders/test_one.frag").write_text(source)
                png = folder / "render.png"
                result = subprocess.run([str(exe), "-libraryRoot", tmp, "--warmrender", "fixture",
                                         str(png), "105", "64"], capture_output=True, text=True,
                                        env=dict(os.environ, WP_FX_REPORT="1", WP_FORCE_AUDIO_OFF="1"), timeout=40)
                self.assertEqual(result.returncode, 0, result.stderr)
                line = next(s for s in result.stdout.splitlines() if s.startswith("FXREPORT "))
                return json.loads(line[9:]), png.read_bytes()

            red = "void main() { gl_FragColor = vec4(1.,0.,0.,1.); }"
            report, first = run(red)
            self.assertEqual(len(report["drawn"]), 2, report)
            self.assertEqual(run(red)[1], first)
            report, second = run("void main() { gl_FragColor = vec4(0.,1.,0.,1.); }")
            self.assertEqual(len(report["drawn"]), 2, report)
            self.assertNotEqual(first, second)
            report, _ = run("void main() { not valid GLSL; }")
            self.assertEqual(len(report["errors"]), 1, report)
            self.assertEqual(report["drawn"], ["@runtime/1/test_two"])

    def test_two_pass_materials_and_vertex_sampling(self):
        """A half-size red FBO plus a green override must match solid yellow."""
        import struct
        import subprocess
        import tempfile

        def texture(width, rgba):
            pixels = bytes(rgba) * (width * width)
            return (b"TEXV0005\0TEXI0001\0" + struct.pack("<7i", 0, 2, width, width, width, width, 0)
                    + b"TEXB0003\0" + struct.pack("<8i", 1, -1, 1, width, width, 0, len(pixels), len(pixels))
                    + pixels)

        exe = Path(os.environ["WE_TEST_APP"]).resolve() / "Contents/MacOS/LiveWallpaper"
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "fixture"
            for sub in ("effects/mix_test", "materials", "shaders"):
                (root / sub).mkdir(parents=True)
            (root / "project.json").write_text('{"type":"scene","file":"scene.json","title":"Test"}')
            definition = "effects/mix_test/effect.json"
            effect = dict(file=definition, passes=[dict(combos={"MODE": 1}),
                                                   dict(combos={"MODE": 2}, textures=[None, "green"])])
            layer = dict(id=1, name="test", solid=True, image="models/util/solidlayer.json",
                         origin="16 16 0", size="32 32", scale="1 1 1", effects=[effect])
            scene = dict(general=dict(orthogonalprojection=dict(width=32, height=32)), objects=[layer])
            (root / "scene.json").write_text(json.dumps(scene))
            (root / definition).write_text(json.dumps(dict(
                fbos=[dict(name="half", scale=2)],
                passes=[dict(target="half", material="materials/first.json"),
                        dict(material="materials/second.json", bind=[dict(index=0, name="half", conditions=[{"MODE": 2}])])])))
            for stage in ("first", "second"):
                material = dict(passes=[dict(shader=stage, textures=[None, "red"])])
                (root / f"materials/{stage}.json").write_text(json.dumps(material))
            (root / "materials/red.tex").write_bytes(texture(2, [255, 0, 0, 255]))
            (root / "materials/green.tex").write_bytes(texture(4, [0, 255, 0, 255]))
            attributes = "attribute vec3 a_Position;\nattribute vec2 a_TexCoord;\n"
            (root / "shaders/first.vert").write_text(attributes + """
uniform sampler2D g_Texture1;
uniform vec4 g_Texture1Resolution;
varying vec4 v_Color;
void main() {
    gl_Position = vec4(a_Position, 1.0);
    v_Color = texSample2DLod(g_Texture1, vec2(0.5), 0.0) * (g_Texture1Resolution.x / 2.);
}
""")
            (root / "shaders/first.frag").write_text("""
varying vec4 v_Color;
void main() {
#if MODE == 1
    gl_FragColor = v_Color;
#else
    gl_FragColor = vec4(0.);
#endif
}
""")
            (root / "shaders/second.vert").write_text(attributes + "void main(){gl_Position=vec4(a_Position,1.);}")
            second = root / "shaders/second.frag"

            def render(fragment):
                second.write_text(fragment)
                out = root / "test.png"
                proc = subprocess.run([str(exe), "-libraryRoot", tmp, "--warmrender", "fixture", str(out), "105", "32"],
                                      env=dict(os.environ, WP_FX_REPORT="1", WP_FORCE_AUDIO_OFF="1"),
                                      capture_output=True, text=True, timeout=45)
                self.assertEqual(proc.returncode, 0, proc.stderr)
                report = json.loads(next(s[9:] for s in proc.stdout.splitlines() if s.startswith("FXREPORT ")))
                self.assertFalse(report["errors"], report)
                self.assertFalse(report["gaps"], report)
                self.assertEqual(len(report["drawn"]), 1, report)
                return out.read_bytes()

            expected = render("void main(){gl_FragColor=vec4(1.,1.,0.,1.);}")
            composite = """
uniform sampler2D g_Texture0;
uniform sampler2D g_Texture1;
uniform vec4 g_Texture1Resolution;
void main() {
    vec4 a = texSample2D(g_Texture0, vec2(0.5));
    vec4 b = texSample2D(g_Texture1, vec2(0.5));
    gl_FragColor = vec4(a.r, b.g * (g_Texture1Resolution.x / 4.), 0., 1.);
}
"""
            self.assertEqual(render(composite), expected, "per-pass bindings differ from solid yellow")
            self.assertNotEqual(render("void main(){gl_FragColor=vec4(1.,0.,0.,1.);}"), expected)

            # Run the same shader as a full-screen post effect, independently
            # of GPULayer's texture-loading and render paths.
            del layer["effects"]
            scene["objects"].append(dict(id=2, name="post", image="models/util/fullscreenlayer.json",
                                         origin="16 16 0", size="32 32", effects=[effect]))
            (root / "scene.json").write_text(json.dumps(scene))
            self.assertEqual(render(composite), expected, "post-process bindings differ from solid yellow")
