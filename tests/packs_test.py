"""packs.py: which wheel fits, and which packages are packs.

    python3 -I tests/packs_test.py

Standard library only, like packs.py, which runs on base0's system Python.
"""

import io
import os
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
sys.dont_write_bytecode = True
import packs  # noqa: E402

PY, ARCH, LIBC = (3, 12), "x86_64", (2, 39)


def rank(filename: str):
    return packs.wheel_rank(filename, PY, ARCH, LIBC)


class WheelRank(unittest.TestCase):
    def test_cp312_manylinux_fits(self):
        self.assertIsNotNone(rank("torch-2.15.0-cp312-cp312-manylinux_2_28_x86_64.whl"))

    def test_other_python_arch_or_os_does_not_fit(self):
        for f in (
            "torch-2.15.0-cp313-cp313-manylinux_2_28_x86_64.whl",
            "torch-2.15.0-cp312-cp312-manylinux_2_28_aarch64.whl",
            "torch-2.15.0-cp312-cp312-win_amd64.whl",
            "torch-2.15.0-cp312-cp312-macosx_14_0_arm64.whl",
            "triton-3.9.0-cp314-cp314t-manylinux_2_27_x86_64.manylinux_2_28_x86_64.whl",
            "x-1.0-py3-none-musllinux_1_2_x86_64.whl",
        ):
            self.assertIsNone(rank(f), f)

    def test_newer_glibc_than_the_host_does_not_fit(self):
        self.assertIsNone(rank("x-1.0-py3-none-manylinux_2_40_x86_64.whl"))

    def test_legacy_manylinux_names_fit(self):
        # x86_64 has an underscore of its own: the platform is not split on it.
        self.assertIsNotNone(rank("nvidia_cusparselt_cu13-0.8.1-py3-none-manylinux2014_x86_64.whl"))
        self.assertIsNotNone(rank("x-1.0-cp312-cp312-manylinux1_x86_64.whl"))

    def test_abi3_prefers_the_newest_cp3x(self):
        old = rank("cryptography-46.0.3-cp38-abi3-manylinux_2_34_x86_64.whl")
        new = rank("cryptography-46.0.3-cp311-abi3-manylinux_2_34_x86_64.whl")
        self.assertGreater(new, old)

    def test_cp312_beats_abi3_beats_pure_python(self):
        a = rank("x-1.0-cp312-cp312-manylinux_2_17_x86_64.whl")
        b = rank("x-1.0-cp39-abi3-manylinux_2_17_x86_64.whl")
        c = rank("x-1.0-py3-none-any.whl")
        self.assertGreater(a, b)
        self.assertGreater(b, c)


LOCK = """
version = 1
[[package]]
name = "torch"
version = "2.15.0"
wheels = [
    { url = "https://x/torch-2.15.0-cp312-cp312-manylinux_2_28_x86_64.whl", hash = "sha256:6d8c86f4e33a9f12a58149bd9b0d64351632b8eb44479be8ff85e5389932dd79", size = 539172785 },
    { url = "https://x/torch-2.15.0-cp312-cp312-manylinux_2_28_aarch64.whl", hash = "sha256:%s", size = 483664949 },
]
[[package]]
name = "small"
version = "1.0"
wheels = [{ url = "https://x/small-1.0-py3-none-any.whl", hash = "sha256:%s", size = 1000 }]
[[package]]
name = "from-git"
version = "0.1"
source = { git = "https://x/from_git.git" }
""" % ("a" * 64, "b" * 64)


class Main(unittest.TestCase):
    def run_packs(self, dry_run: str) -> str:
        with tempfile.NamedTemporaryFile("w", suffix=".lock", delete=False) as f:
            f.write(LOCK)
        out = io.StringIO()
        try:
            with mock.patch.object(sys, "argv", ["packs.py", f.name]), \
                    mock.patch.object(sys, "stdin", io.StringIO(dry_run)), \
                    mock.patch.object(packs, "glibc", return_value=LIBC), \
                    mock.patch.object(packs.platform, "machine", return_value=ARCH), \
                    mock.patch.object(packs.sys, "version_info", (3, 12, 3)), \
                    redirect_stdout(out):
                packs.main()
        finally:
            os.unlink(f.name)
        return out.getvalue()

    def test_only_big_wheels_are_packs(self):
        out = self.run_packs("Would install 3 packages\n + torch==2.15.0\n + small==1.0\n + from-git==0.1\n")
        self.assertEqual(out.split(), [
            "torch-2.15.0-6d8c86f4e33a", "torch", "2.15.0",
            "https://x/torch-2.15.0-cp312-cp312-manylinux_2_28_x86_64.whl",
            "sha256:6d8c86f4e33a9f12a58149bd9b0d64351632b8eb44479be8ff85e5389932dd79",
        ])

    def test_a_package_not_installed_is_not_a_pack(self):
        self.assertEqual(self.run_packs("Would install 1 package\n + small==1.0\n"), "")

    def test_a_package_uv_lock_does_not_list_fails(self):
        with self.assertRaises(SystemExit):
            self.run_packs("Would install 1 package\n + other==1.0\n")

    def test_input_that_is_not_a_dry_run_fails(self):
        with self.assertRaises(SystemExit):
            self.run_packs("error: No `project` table found\n")


if __name__ == "__main__":
    unittest.main()
