"""The spare-connector VDD: a real port, borrowed for the length of a session.

Strictly better than evdi wherever a machine has a free connector. The display
lives on the GPU that will encode it — so no cross-device buffer import, which
is what turns an evdi VDD into a black screen on a discrete GPU — and it needs
no kernel module, so no packaging, no DKMS, and no Secure Boot enrollment.
"""

import os
import subprocess
from types import SimpleNamespace

import pytest
from conftest import FakeRunner

from zenith_display.detect import Connector, Environment
from zenith_display.modes import Mode
from zenith_display.providers import chain_for
from zenith_display.providers.drm_debugfs import DrmDebugfsProvider


def _env(**kw):
    defaults = dict(session_type="wayland", desktop="kde", distro="fedora", tools={},
                    connectors=[], is_root=False, has_passwordless_sudo=False)
    defaults.update(kw)
    return Environment(**defaults)


def _spare(name="DP-1", driver="nvidia", card="card1", vendor=""):
    return Connector(sysfs=f"/sys/class/drm/{card}-{name}", name=name,
                     status="disconnected", enabled=False, driver=driver,
                     card=card, vendor=vendor)


@pytest.fixture
def helper(monkeypatch):
    """The machine has the privileged helper installed."""
    from zenith_display.providers import drm_debugfs
    monkeypatch.setattr(drm_debugfs, "_helper", lambda: "/usr/local/bin/zenith-drm-vdd")


def test_the_helper_is_enough_no_blanket_root_needed(helper):
    """It used to demand passwordless sudo for *everything*, so on a machine
    that only grants the one narrow helper it reported 'requires root' and never
    fired — which is exactly the machine it was designed for."""
    ok, reason = DrmDebugfsProvider().probe(_env(connectors=[_spare()]), FakeRunner())
    assert ok, reason
    assert "DP-1" in reason


def test_no_spare_connector_means_no(helper):
    ok, reason = DrmDebugfsProvider().probe(_env(connectors=[]), FakeRunner())
    assert not ok and "borrowable" in reason


def test_create_drives_the_helper_not_a_shell(helper, tmp_path, monkeypatch):
    """The sudoers rule permits exactly one command. Anything that shells out to
    `sudo sh -c 'cat > /sys/...'` is both unrunnable here and a hole wide enough
    to write any file on the system."""
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path))
    runner = FakeRunner()
    name = DrmDebugfsProvider().create(_env(connectors=[_spare()]), runner, Mode(2420, 1668, 120))
    assert name == "DP-1"
    argv = runner.trace[-1]
    assert argv[:2] == ["sudo", "-n"]
    assert argv[2].endswith("zenith-drm-vdd")
    assert argv[3:5] == ["on", "DP-1"]
    assert not any(a == "sh" for a in argv), f"must not shell out: {argv}"


def test_destroy_tears_the_connector_back_down(helper):
    runner = FakeRunner()
    DrmDebugfsProvider().destroy(_env(connectors=[_spare()]), runner, {"vdd_output": "DP-1"})
    argv = runner.trace[-1]
    assert argv[3:5] == ["off", "DP-1"]


def test_a_spare_connector_outranks_evdi():
    """No kernel module, no packaging, no Secure Boot — and the display lives on
    the GPU that encodes it, so the buffer never has to cross devices."""
    names = [p.name for p in chain_for(_env(connectors=[_spare()]))]
    assert names.index("drm-debugfs") < names.index("evdi")


def test_it_borrows_a_port_on_the_gpu_that_encodes(helper):
    """A hybrid laptop's iGPU sorts first by connector name, and that is how the
    virtual display ended up on the card that was not encoding.

    Measured on an RTX 4050 + Radeon 680M laptop: the AMD iGPU owns DP-1..DP-5,
    the NVIDIA dGPU owns DP-6, and NVENC takes the session. Ranked by name alone
    the VDD lands on DP-1, and because a dma-buf from the iGPU cannot be imported
    into CUDA the whole stream silently drops to memory buffers — a full readback
    per frame, which holds up at 1080p and collapses at 2420x1668.
    """
    amd = [_spare(f"DP-{n}", driver="amdgpu", card="card1") for n in range(1, 6)]
    nvidia = _spare("DP-6", driver="nvidia", card="card0", vendor="0x10de")
    env = _env(connectors=[*amd, nvidia], encoder_card="card0")

    ok, reason = DrmDebugfsProvider().probe(env, FakeRunner())
    assert ok, reason
    assert "DP-6" in reason, f"must borrow the encoder GPU's port, got: {reason}"


def test_a_cross_gpu_port_still_works_but_says_so(helper):
    """Every port on the encoder's GPU occupied. Borrowing the other card's is
    still the right answer — a working stream beats no stream — but the cost is
    invisible from outside and reads as a host that cannot keep up, so name it."""
    env = _env(connectors=[_spare("DP-1", driver="amdgpu", card="card1")],
               encoder_card="card0")
    ok, reason = DrmDebugfsProvider().probe(env, FakeRunner())
    assert ok, reason
    assert "DP-1" in reason
    assert "system memory" in reason, f"the penalty must be stated: {reason}"


def test_no_encoder_card_falls_back_to_ranking_by_name(helper):
    """Software encoding, or a GPU we do not recognise: there is no card to
    prefer, so the old ordering stands rather than becoming arbitrary."""
    env = _env(connectors=[_spare("DP-2", card="card1"), _spare("DP-1", card="card1")],
               encoder_card="")
    ok, reason = DrmDebugfsProvider().probe(env, FakeRunner())
    assert ok and "DP-1" in reason


def test_reclaims_our_own_stale_vdd_before_taking_a_fresh_port(helper):
    """A forced connector we never released is not a spare — and left alone it
    becomes a permanent fixture showing the last client's resolution. Within the
    encoder's GPU, ours comes first."""
    ours = Connector(sysfs="/sys/class/drm/card0-DP-7", name="DP-7", status="connected",
                     enabled=True, monitor="Zenith-VDD", is_vdd=True, driver="nvidia",
                     card="card0", vendor="0x10de")
    fresh = _spare("DP-6", driver="nvidia", card="card0", vendor="0x10de")
    env = _env(connectors=[fresh, ours], encoder_card="card0")
    ok, reason = DrmDebugfsProvider().probe(env, FakeRunner())
    assert ok and "DP-7" in reason, f"must reclaim our own VDD first: {reason}"


def test_it_never_borrows_the_laptop_panel(helper):
    panel = Connector(sysfs="/sys/class/drm/card1-eDP-1", name="eDP-1",
                      status="disconnected", enabled=False, driver="nvidia")
    ok, _ = DrmDebugfsProvider().probe(_env(connectors=[panel]), FakeRunner())
    assert not ok


def test_setup_installs_the_helper_even_though_root_could_manage_without_it(monkeypatch):
    """`sudo zenith-display setup` printed "provider ready: drm-debugfs" and
    installed nothing.

    Setup runs as root; streaming does not. Root can write the two kernel files
    directly, so probe() said yes — and because ensure() only ran when probe()
    said no, the helper and its sudoers rule were never installed. The user, who
    is not root, then found no helper and fell through to evdi: a kernel module,
    on hardware that needed none.

    ensure() is what setup is *for*. It must run whether or not probe passes.
    """
    from zenith_display import providers
    from zenith_display.providers import drm_debugfs

    ensured = []

    class Fake(drm_debugfs.DrmDebugfsProvider):
        def probe(self, env, runner):
            # What root sees before setup: capable, but nothing installed.
            return (True, "can borrow DP-1") if ensured else (False, "no helper")

        def ensure(self, env, runner):
            ensured.append(True)
            return True

    monkeypatch.setattr(providers, "chain_for", lambda env: [Fake()])
    chosen, _report = providers.choose(_root_env(), FakeRunner({}), bootstrap=True)

    assert ensured, "setup must install the helper, not merely ask root if it could cope"
    assert chosen is not None


def test_root_without_the_helper_is_not_ready(monkeypatch):
    """`_run` drives the helper even as root, so "I am root" was never the same
    thing as "this will work" — it just looked like it."""
    from zenith_display.providers import drm_debugfs

    monkeypatch.setattr(drm_debugfs, "_helper", lambda: None)
    ok, reason = drm_debugfs.DrmDebugfsProvider().probe(_root_env(), FakeRunner({}))
    assert not ok
    assert "helper" in reason


def _root_env():
    from zenith_display.detect import Connector, Environment
    return Environment(
        session_type="wayland", desktop="kde", distro="fedora", tools={},
        connectors=[Connector(sysfs="/sys/class/drm/card1-DP-1", name="DP-1",
                              status="disconnected", enabled=False, monitor=None,
                              is_vdd=False, driver="nvidia")],
        is_root=True, has_passwordless_sudo=True)


# ------------------------------------------------------------- the helper itself

_HELPER_SOURCE = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                              "helpers", "zenith-drm-vdd")


@pytest.fixture
def fake_sys(tmp_path):
    """The helper, rewritten to work on a fake /sys holding card1-DP-1.

    The real script hardcodes /sys on purpose: it runs as root under a NOPASSWD
    rule, so nothing the caller controls may move the paths it writes. The test
    rewrites a copy instead of giving the script an override.
    """
    root = tmp_path / "root"
    connector = root / "sys/class/drm/card1-DP-1"
    connector.mkdir(parents=True)
    (connector / "status").write_text("detect")
    (root / "sys/class/drm/card1").mkdir()
    (root / "sys/class/drm/card1/uevent").write_text("")
    debug = root / "sys/kernel/debug/dri/1/DP-1"
    debug.mkdir(parents=True)
    (debug / "edid_override").write_text("")

    script = tmp_path / "zenith-drm-vdd"
    with open(_HELPER_SOURCE, encoding="utf-8") as fh:
        script.write_text(fh.read().replace("/sys/", f"{root}/sys/"))
    edid = tmp_path / "vdd.edid"
    edid.write_bytes(b"\x00\xff\xff\xff\xff\xff\xff\x00fake-edid")

    def run(*args):
        return subprocess.run(["bash", str(script), *args], capture_output=True, text=True)

    return SimpleNamespace(run=run, connector=connector, debug=debug, edid=edid,
                           uevent=root / "sys/class/drm/card1/uevent")


def test_on_announces_the_display_when_the_driver_has_no_trigger_hotplug(fake_sys):
    """nvidia-drm: the connector went `connected` with the client's mode, and KWin
    never heard. The DRM core only sends the hotplug uevent from its poll loop,
    which DP/HDMI drivers do not run, and only amdgpu has trigger_hotplug — so the
    stream mirrored the desktop. A "change" uevent on the card is what KWin rescans on."""
    result = fake_sys.run("on", "DP-1", str(fake_sys.edid))
    assert result.returncode == 0, result.stderr
    assert (fake_sys.connector / "status").read_text() == "on"
    assert (fake_sys.debug / "edid_override").read_bytes() == fake_sys.edid.read_bytes()
    assert fake_sys.uevent.read_text() == "change"


def test_off_announces_the_removal_too(fake_sys):
    """Without it the compositor keeps a display whose connector is gone."""
    result = fake_sys.run("off", "DP-1")
    assert result.returncode == 0, result.stderr
    assert (fake_sys.connector / "status").read_text() == "detect"
    assert (fake_sys.debug / "edid_override").read_text() == "reset"
    assert fake_sys.uevent.read_text() == "change"


def test_trigger_hotplug_is_used_where_the_driver_has_one(fake_sys):
    """amdgpu re-probes and sends the uevent itself; a second event is noise."""
    (fake_sys.debug / "trigger_hotplug").write_text("")
    result = fake_sys.run("on", "DP-1", str(fake_sys.edid))
    assert result.returncode == 0, result.stderr
    assert (fake_sys.debug / "trigger_hotplug").read_text() == "1"
    assert fake_sys.uevent.read_text() == ""


def test_the_helper_refuses_a_path_for_a_connector_name(fake_sys):
    result = fake_sys.run("on", "../card1", str(fake_sys.edid))
    assert result.returncode == 2
    assert fake_sys.uevent.read_text() == ""


# ------------------------------------------------- an installed helper goes stale


@pytest.fixture
def installed(tmp_path, monkeypatch):
    """A helper installed by `setup`, and the one this release bundles."""
    from zenith_display.providers import drm_debugfs

    target = tmp_path / "usr-local-bin-zenith-drm-vdd"
    bundled = tmp_path / "bundled-zenith-drm-vdd"
    bundled.write_text("#!/bin/bash\n# new\n")
    target.write_text("#!/bin/bash\n# new\n")
    monkeypatch.setattr(drm_debugfs, "_INSTALL_TARGET", str(target))
    monkeypatch.setattr(drm_debugfs, "_helper", lambda: str(target))
    monkeypatch.setattr(drm_debugfs, "_bundled_helper", lambda: str(bundled))
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path / "state"))
    return SimpleNamespace(target=target, bundled=bundled, module=drm_debugfs)


def test_the_bundled_helper_is_found_next_to_the_package():
    from zenith_display.providers import drm_debugfs

    assert drm_debugfs._bundled_helper() == _HELPER_SOURCE


def test_an_identical_helper_is_current(installed):
    assert not installed.module.helper_outdated()


def test_a_helper_from_an_older_release_is_outdated(installed):
    """Upgrading the package never touches the copy in /usr/local/bin, so the
    hotplug fix would stay absent on every machine that ran setup before it."""
    installed.target.write_text("#!/bin/bash\n# old\n")
    assert installed.module.helper_outdated()


def test_a_helper_setup_did_not_install_is_not_ours_to_judge(installed, monkeypatch):
    installed.target.write_text("#!/bin/bash\n# old\n")
    monkeypatch.setattr(installed.module, "_helper", lambda: "/usr/bin/zenith-drm-vdd")
    assert not installed.module.helper_outdated()


def test_nothing_to_compare_against_is_not_outdated(installed, monkeypatch):
    installed.target.write_text("#!/bin/bash\n# old\n")
    monkeypatch.setattr(installed.module, "_bundled_helper", lambda: None)
    assert not installed.module.helper_outdated()


def test_an_unreadable_helper_is_not_outdated(installed):
    installed.target.unlink()
    assert not installed.module.helper_outdated()


def test_setup_leaves_a_current_helper_alone(installed):
    runner = FakeRunner()
    env = _env(connectors=[_spare()], has_passwordless_sudo=True)
    assert installed.module.DrmDebugfsProvider().ensure(env, runner)
    assert runner.trace == []


def test_setup_replaces_an_outdated_helper(installed):
    installed.target.write_text("#!/bin/bash\n# old\n")
    runner = FakeRunner()
    env = _env(connectors=[_spare()], has_passwordless_sudo=True)
    assert installed.module.DrmDebugfsProvider().ensure(env, runner)
    assert ["sudo", "-n", "install", "-m", "0755", str(installed.bundled),
            str(installed.target)] in runner.trace


def test_setup_without_a_bundled_helper_installs_nothing(installed, monkeypatch):
    monkeypatch.setattr(installed.module, "_helper", lambda: None)
    monkeypatch.setattr(installed.module, "_bundled_helper", lambda: None)
    runner = FakeRunner()
    env = _env(connectors=[_spare()], has_passwordless_sudo=True)
    assert not installed.module.DrmDebugfsProvider().ensure(env, runner)
    assert runner.trace == []


def test_doctor_offers_to_replace_an_outdated_helper(installed):
    from zenith_display import remedy

    installed.target.write_text("#!/bin/bash\n# old\n")
    fix = remedy.check_helper(_env(connectors=[_spare()]))
    assert fix is not None and fix.key == "helper-outdated"
    assert fix.commands == [["zenith-display", "setup"]]


def test_doctor_is_quiet_about_a_current_helper(installed):
    from zenith_display import remedy

    assert remedy.check_helper(_env(connectors=[_spare()])) is None
