"""Package identity contract; synthetic bytes only, no signing or app execution."""
import importlib.machinery
from pathlib import Path
import tempfile
import types
import unittest

TOOL = Path(__file__).resolve().parents[1] / "runtime_identity.py"
identity = types.ModuleType("runtime_identity")
importlib.machinery.SourceFileLoader("runtime_identity", str(TOOL)).exec_module(identity)


class IdentityTests(unittest.TestCase):
    def test_copied_build_and_signing_inputs_are_bound_to_identity(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            build, macos = root / "build", root / "app/Contents/MacOS"
            macos.mkdir(parents=True)
            (build / "vulkan/lib").mkdir(parents=True)
            for name, source in (("cosmicR", "cosmic_destruct"), ("librexruntime.dylib", "librexruntime.dylib"),
                                 ("librexgpu-xenos.dylib", "librexgpu-xenos.dylib"), ("libvulkan.1.dylib", "vulkan/lib/libvulkan.1.dylib")):
                (build / source).write_bytes(b"test code")
                (macos / name).write_bytes(b"test code")
            entitlements, recipe = root / "entitlements", root / "package-app"
            entitlements.write_text("test entitlements")
            recipe.write_text("test recipe")
            (macos.parent / "Info.plist").write_text("test plist")
            first = identity.package_identity(build, macos, entitlements, recipe)
            self.assertEqual(len(first["binary_inputs"]), 4)
            entitlements.write_text("changed entitlements")
            self.assertNotEqual(first, identity.package_identity(build, macos, entitlements, recipe))
            (macos / "cosmicR").write_bytes(b"wrong build copied")
            with self.assertRaisesRegex(ValueError, "does not match"):
                identity.package_identity(build, macos, entitlements, recipe)


if __name__ == "__main__":
    unittest.main()
