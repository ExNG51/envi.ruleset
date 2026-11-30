"""Bookworm index regression fixtures. Exercise the Python entry point shipped in the single-file script."""
import contextlib
from datetime import datetime, timedelta, timezone
from email.parser import Parser
from email.utils import format_datetime, parsedate_to_datetime
import hashlib
import io
from pathlib import Path
import subprocess
import sys
import tempfile
import types
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[2] / "vps/debian-security-maintain.sh"
PROGRAM = compile(SCRIPT.read_text().split("<<'PY'\n", 1)[1].split("\nPY\n", 1)[0], str(SCRIPT), "exec")
EMPTY = hashlib.sha256(b"").hexdigest()
DATA = b"Package: example\n"
DIGEST = hashlib.sha256(DATA).hexdigest()


class Configuration(dict):
    find = dict.get
    find_i = dict.get


class IndexTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.config = Configuration({"APT::Architecture": "amd64"})
        self.apt = types.SimpleNamespace(config=self.config, init=lambda: None, TagSection=Parser().parsestr,
                                         str_to_time=lambda value: int(parsedate_to_datetime(value).timestamp()),
                                         uri_to_filename=lambda uri: uri.split("/")[-2] + "_")
        self.targets = []
        self.available = []
        self.source_options = {"signed-by": "/fixture/KeyRing.gpg " + "abcd" * 10 + "!", "location": "example.sources:1"}
        self.sources = {"debian.sources:1": self.source_options}
        self.now = datetime.now(timezone.utc).replace(microsecond=0)
        self.signature_good = True
        self.signatures = 0
        self.hash_reads = 0
        self.suites = ("bookworm", "bookworm-security", "bookworm-updates")
        self.hashes = {suite: {} for suite in self.suites}
        for suite in self.suites:
            self.target(suite)

    def target(self, suite, component="main", arch="amd64", *, present=True, size=len(DATA), force=False):
        key = f"{component}/binary-{arch}/Packages"
        self.hashes[suite][key] = (EMPTY if size == 0 else DIGEST, size)
        uri = f"https://fixture.invalid/{suite}/"
        filename = self.root / (suite + "_" + key.replace("/", "_"))
        row = dict(RELEASE=suite, BASE_URI=uri, SOURCESENTRY="/fixture/debian.sources:1", METAKEY=key,
                   ARCHITECTURE=arch, COMPONENT=component, FILENAME=str(filename), URI=uri + key)
        row["Force-Support-For-All"] = "yes" if force else "$(Force-Support-For-All)"
        self.targets.append(row)
        if present:
            filename.write_bytes(DATA)
            self.available.append(dict(row, CODENAME=suite, ORIGIN="Debian", LABEL=self.label(suite), TRUSTED="yes"))

    @staticmethod
    def label(suite):
        return "Debian-Security" if suite.endswith("-security") else "Debian"

    def release(self, suite, *, architectures="amd64 all", extra="", date=None):
        lines = "".join(f" {digest} {size} {name}\n" for name, (digest, size) in self.hashes[suite].items())
        body = (f"Origin: Debian\nLabel: {self.label(suite)}\nCodename: {suite}\n"
                f"Date: {format_datetime(date or self.now)}\nComponents: main contrib non-free non-free-firmware\nArchitectures: {architectures}\n{extra}SHA256:\n{lines}")
        path = self.root / (suite + "_InRelease")
        path.write_text("-----BEGIN PGP SIGNED MESSAGE-----\nHash: SHA256\n\n" + body + "-----BEGIN PGP SIGNATURE-----\nfixture\n")

    def run_indexes(self, mode="preview"):
        for suite in self.suites:
            if not (self.root / (suite + "_InRelease")).exists():
                self.release(suite)
        columns = ("location", "signed-by", "date-max-future", "valid-until-min", "valid-until-max")
        (self.root / "source-options").write_bytes(b"".join(
            value.encode() + b"\0" for entry, opts in self.sources.items()
            for value in [entry, *(opts.get(key, "") for key in columns)]))
        fields_arg = "--format"

        def targets(command, **kwargs):
            if command[0] == "apt-config":
                return "Config-Item: APT::Hashes::SHA1::Untrusted=1\n"
            if command[0] == "dpkg-query":
                return "installed amd64\ninstalled mipsel\n"
            fields = command[command.index(fields_arg) + 1].split("\t")
            rows = self.targets if "--no-release-info" in command else self.available
            return "".join("\t".join(r.get(f[2:-1], f) for f in fields) + "\n" for r in rows)

        def verify(command, **kwargs):
            self.assertEqual(command[0], "/usr/lib/apt/methods/gpgv")
            self.assertTrue(kwargs["input"].startswith("601 Configuration\nConfig-Item: APT::Hashes::SHA1::Untrusted=1\n\n600 URI Acquire\n"))
            self.assertIn("Signed-By: /fixture/KeyRing.gpg," + "ABCD" * 10 + "!", kwargs["input"])
            self.signatures += 1
            return subprocess.CompletedProcess(command, 0, "201 URI Done\n" if self.signature_good else "400 URI Failure\n", "")

        def cat_file(command, **kwargs):
            self.assertEqual(command[:2], ["/usr/lib/apt/apt-helper", "cat-file"])
            self.hash_reads += 1
            return original_popen(["cat", command[2]], **kwargs)

        original_popen = subprocess.Popen
        output = io.StringIO()
        with (patch.dict(sys.modules, {"apt_pkg": self.apt}),
              patch.object(sys, "argv", ["-", "indexes", str(self.root), mode]),
              patch.object(subprocess, "check_output", side_effect=targets),
              patch.object(subprocess, "run", side_effect=verify),
              patch.object(subprocess, "Popen", side_effect=cat_file),
              contextlib.redirect_stdout(output)):
            exec(PROGRAM, {})
        return output.getvalue()

    def test_vps_empty_components(self):
        for component in ("contrib", "non-free", "non-free-firmware"):
            self.target("bookworm-updates", component, present=False, size=0)
        self.assertIn("3 个空索引", self.run_indexes("apply"))
        self.assertEqual(self.hash_reads, len(self.suites))
        self.assertIn("3 个空索引", self.run_indexes())
        self.assertEqual(self.hash_reads, 2 * len(self.suites))
        self.assertEqual(self.signatures, 6)

    def test_missing_required_binary_all(self):
        self.target("bookworm-security", arch="all", present=False)
        with self.assertRaisesRegex(SystemExit, rf"bookworm-security/main/all.*{len(DATA)} 字节"):
            self.run_indexes()

    def test_unneeded_all_and_foreign_arch(self):
        self.target("bookworm", arch="all", present=False)
        self.target("bookworm", arch="mipsel", present=False)
        del self.hashes["bookworm"]["main/binary-mipsel/Packages"]
        self.release("bookworm", architectures="amd64 all", extra="No-Support-for-Architecture-all: Packages\n")
        self.assertIn("mipsel", self.run_indexes())

    def test_core_index_always_required(self):
        self.available = [r for r in self.available if r["RELEASE"] != "bookworm-security"]
        self.hashes["bookworm-security"]["main/binary-amd64/Packages"] = (EMPTY, 0)
        with self.assertRaisesRegex(SystemExit, "bookworm-security/main/amd64"):
            self.run_indexes("apply")

    def test_future_and_effective_max_age(self):
        self.release("bookworm", date=self.now + timedelta(hours=1))
        with self.assertRaisesRegex(SystemExit, "未来|尚未生效"):
            self.run_indexes()
        self.release("bookworm", date=self.now - timedelta(hours=1))
        self.config["Acquire::Max-ValidTime::Debian"] = 1800
        with self.assertRaisesRegex(SystemExit, "过期"):
            self.run_indexes()
        self.source_options["valid-until-max"] = "7200"
        self.run_indexes()

    def test_nonzero_foreign_target_and_unadvertised_supported_component(self):
        self.target("bookworm", arch="mipsel", present=False)
        with self.assertRaisesRegex(SystemExit, "bookworm/main/mipsel.*缺少 Packages"):
            self.run_indexes()
        self.target("bookworm-updates", component="non-free", present=False)
        del self.hashes["bookworm-updates"]["non-free/binary-amd64/Packages"]
        self.release("bookworm-updates")
        self.targets = [r for r in self.targets if r["ARCHITECTURE"] != "mipsel"]
        with self.assertRaisesRegex(SystemExit, "non-free/amd64.*SHA256"):
            self.run_indexes()

    def test_explicit_all_and_different_release_entries(self):
        self.target("bookworm", arch="all", present=False, force=True)
        self.release("bookworm", extra="No-Support-for-Architecture-all: Packages\n")
        with self.assertRaisesRegex(SystemExit, "bookworm/main/all.*缺少 Packages"):
            self.run_indexes()
        self.targets.pop()
        self.target("bookworm", component="contrib")
        self.targets[-1]["SOURCESENTRY"] = "/fixture/debian.sources:2"
        self.sources["debian.sources:2"] = dict(self.source_options, **{"date-max-future":"3600"})
        self.release("bookworm", date=self.now + timedelta(minutes=15))
        self.run_indexes()

    def test_min_valid_time_without_extending_maximum(self):
        self.release("bookworm", date=self.now - timedelta(hours=2),
                     extra="Valid-Until: " + format_datetime(self.now - timedelta(hours=1)) + "\n")
        self.source_options["valid-until-min"] = "86400"
        self.run_indexes()
        self.source_options["valid-until-max"] = "300"
        with self.assertRaisesRegex(SystemExit, "过期"):
            self.run_indexes()

    def test_cleartext_canonicalization(self):
        self.release("bookworm")
        path = self.root / "bookworm_InRelease"
        path.write_bytes(path.read_text().replace("\n", " \t\r\n").encode())
        self.run_indexes()

    def test_signature_failure_even_when_no_index_downloaded(self):
        self.available.clear()
        self.signature_good = False
        for mode in ("apply", "preview"):
            with self.subTest(mode=mode), self.assertRaisesRegex(SystemExit, "example.sources:1.*Signed-By"):
                self.run_indexes(mode)

    def test_mode_specific_missing_diagnostics(self):
        self.available = [r for r in self.available if r["RELEASE"] != "bookworm-security"]
        for mode, hint in (("apply", "刷新后仍缺失"), ("preview", "请执行正常维护")):
            with self.subTest(mode=mode), self.assertRaisesRegex(SystemExit, "bookworm-security/main/amd64.*" + hint):
                self.run_indexes(mode)

    def test_foreign_architecture_without_uncompressed_sha256(self):
        self.target("bookworm", arch="mipsel", present=False)
        key = "main/binary-mipsel/Packages"
        self.hashes["bookworm"][key + ".xz"] = self.hashes["bookworm"].pop(key)
        with self.assertRaisesRegex(SystemExit, "bookworm/main/mipsel.*SHA256"):
            self.run_indexes()

    def test_damaged_package_cache(self):
        Path(self.available[0]["FILENAME"]).write_bytes(b"wrong")
        for mode in ("preview", "apply"):
            with self.subTest(mode=mode), self.assertRaisesRegex(SystemExit, "不匹配"):
                self.run_indexes(mode)


if __name__ == "__main__":
    unittest.main()
