"""Use a pseudo-terminal for the real confirmation prompt. All boot and reboot operations are fixtures."""
import errno
import os
from pathlib import Path
import pty
import select
import time
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[2] / "vps/debian-security-maintain.sh"
OLD = "6.1.0-34-cloud-amd64"
NEW = "6.1.0-57-cloud-amd64"
PIN = f"Advanced options for Debian GNU/Linux>Debian GNU/Linux, with Linux {OLD}"
PROMPT = "确认执行以上操作并立即重启？"


def menu(default, kernel):
    return f'''if [ "${{next_entry}}" ]; then
    set default="${{next_entry}}"
else
    set default="{default}"
fi
### BEGIN /etc/grub.d/10_linux ###
menuentry 'Debian GNU/Linux' --class gnu-linux --class os {{
    linux /boot/vmlinuz-{kernel} root=UUID=test ro
    initrd /boot/intel-ucode.img /boot/initrd.img-{kernel}
}}
'''


HARNESS = r'''
source "$1"
cd "$2"
work="$PWD/work" grub_defaults="$PWD/grub" grub_cfg="$PWD/grub.cfg" grub_backups="$PWD/backups"
log="$work/run.log" reboot_target=$3
uname() { printf '%s\n' '6.1.0-34-cloud-amd64'; }
hostname() { echo fixture-vps; }
boot_files_present() { [[ ! -e missing-boot && $1 == "$reboot_target" ]]; }
dpkg-query() { echo installed; }
dpkg() { [[ $1 == --compare-versions && $3 == ge ]]; }
findmnt() { return 1; }
grub-script-check() { [[ -s $1 ]] && ! grep -q invalid-syntax "$1"; }
grub-editenv() { cat "$1"; }
grub-mkconfig() {
    [[ $1 == -o && $2 != "$grub_cfg" ]] || return 1
    [[ ! -e generator-failure ]] || return 1
    cp candidate "$2"
}
systemctl() { [[ $# == 1 && $1 == reboot ]] || return 1; echo requested >> reboot-requests; }
run_logged() { "$@"; }
# Darwin mv has no GNU -T. The fixture destinations are all regular files.
if [[ $OSTYPE == darwin* ]]; then
    mv() { if [[ $1 == -fT ]]; then shift; fi; command mv "$@"; }
fi
offer_kernel_reboot
'''


class RebootTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        for name in ("work", "backups", "grub.d"):
            (self.root / name).mkdir()
        self.source = self.root / "grub.d/provider.cfg"
        self.original = f'# old pin\nGRUB_DEFAULT="{PIN}"  # boot\nGRUB_TIMEOUT=5\n'
        self.source.write_text(self.original)
        self.cfg = self.root / "grub.cfg"
        self.cfg.write_text(menu(PIN, NEW))
        (self.root / "candidate").write_text(menu("0", NEW))
        (self.root / "grubenv").touch()

    def invoke(self, answer="y", terminal=True, target=NEW):
        args = ["bash", "-c", HARNESS, "_", str(SCRIPT), str(self.root), target]
        if not terminal:
            proc = subprocess.run(args, input=answer+"\n", text=True, capture_output=True, timeout=5)
            return proc.returncode, proc.stdout + proc.stderr
        master, slave = pty.openpty()
        try:
            proc = subprocess.Popen(args, stdin=slave, stdout=slave, stderr=slave)
            output = bytearray()
            deadline = time.monotonic() + 8
            sent = False
            while time.monotonic() < deadline:
                if select.select([master], [], [], 0.05)[0]:
                    try:
                        chunk = os.read(master, 4096)
                    except OSError as exc:
                        if exc.errno == errno.EIO:
                            break
                        raise
                    if not chunk:
                        break
                    output.extend(chunk)
                    if not sent and PROMPT.encode() in output:
                        os.write(master, (answer + "\n").encode())
                        sent = True
                elif proc.poll() is not None:
                    break
            else:
                proc.kill()
                proc.wait()
                self.fail("提示未完成：" + output.decode())
            return proc.wait(timeout=2), output.decode()
        finally:
            os.close(slave)
            os.close(master)

    def assert_untouched(self):
        self.assertEqual(self.source.read_text(), self.original)
        self.assertFalse((self.root / "reboot-requests").exists())

    def test_confirm_repair_and_reboot(self):
        rc, output = self.invoke()
        self.assertEqual(rc, 0, output)
        self.assertEqual(output.count(PROMPT), 1)
        self.assertEqual(self.source.read_text(), self.original.replace(f'"{PIN}"', '0'))
        self.assertEqual(self.cfg.read_text(), menu("0", NEW))
        self.assertEqual((self.root / "reboot-requests").read_text(), "requested\n")
        backup, = (self.root / "backups").iterdir()
        self.assertEqual((backup / "defaults").read_text(), self.original)
        self.assertEqual((backup / "grub.cfg").read_text(), menu(PIN, NEW))

    def test_default_no_and_noninteractive(self):
        for answer, tty in [("", True), ("n", True), ("y", False)]:
            with self.subTest(answer=answer, tty=tty):
                rc, output = self.invoke(answer, tty)
                self.assertEqual(rc, 0, output)
                self.assertEqual(PROMPT in output, tty)
                self.assert_untouched()
                self.assertEqual(list((self.root / "backups").iterdir()), [])

    def test_no_prompt_without_pending_kernel_or_safe_plan(self):
        for scenario in ("no-target", "missing-boot", "next-entry", "saved", "duplicate"):
            with self.subTest(scenario=scenario):
                extra = self.root / "grub"
                target = "" if scenario == "no-target" else NEW
                (self.root / "grubenv").write_text("next_entry=custom" if scenario == "next-entry" else "")
                self.cfg.write_text(menu("${saved_entry}" if scenario == "saved" else PIN, NEW))
                if scenario == "missing-boot":
                    (self.root / "missing-boot").touch()
                if scenario == "duplicate":
                    extra.write_text(self.original)
                rc, output = self.invoke(target=target)
                self.assertEqual(rc, 0, output)
                self.assertNotIn(PROMPT, output)
                self.assert_untouched()
                (self.root / "missing-boot").unlink(missing_ok=True)

    def test_restore_on_bad_generation(self):
        for candidate in (menu("0", OLD), menu(PIN, NEW), menu("0", NEW).replace("initrd.img-", "wrong-"),
                          "submenu 'Other' {\n}\n" + menu("0", NEW), "invalid-syntax\n" + menu("0", NEW)):
            with self.subTest(candidate=candidate):
                (self.root / "candidate").write_text(candidate)
                rc, output = self.invoke()
                self.assertNotEqual(rc, 0, output)
                self.assertIn("已恢复", output)
                self.assert_untouched()
                self.assertEqual(self.cfg.read_text(), menu(PIN, NEW))
        (self.root / "generator-failure").touch()
        rc, output = self.invoke()
        self.assertNotEqual(rc, 0, output)
        self.assert_untouched()

    def test_reboot_failure_keeps_verified_configuration(self):
        block = HARNESS.replace('echo requested >> reboot-requests', 'return 1')
        from unittest.mock import patch
        with patch.dict(globals(), HARNESS=block):
            rc, output = self.invoke()
        self.assertNotEqual(rc, 0, output)
        self.assertIn("菜单已更新并通过检查", output)
        self.assertEqual(self.cfg.read_text(), menu("0", NEW))
        self.assertIn("GRUB_DEFAULT=0", self.source.read_text())

    def test_current_menu_and_stale_menu(self):
        self.source.write_text("GRUB_DEFAULT=0\n")
        self.cfg.write_text(menu("0", NEW).replace("/boot/", "/"))
        rc, output = self.invoke("yes")
        self.assertEqual(rc, 0, output)
        self.assertEqual(list((self.root / "backups").iterdir()), [])
        self.assertTrue((self.root / "reboot-requests").is_file())
        self.cfg.write_text(menu("0", OLD))
        rc, output = self.invoke()
        self.assertEqual(rc, 0, output)
        self.assertEqual(self.cfg.read_text(), menu("0", NEW))


if __name__ == "__main__":
    unittest.main()
