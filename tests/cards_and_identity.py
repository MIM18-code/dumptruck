"""Phase 2 self-test: card-format detection + dataset identity/continuation.

Run:  .venv/bin/python tests/cards_and_identity.py
"""

import json
import os
import shutil
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, HERE)

from dumptruck import cards  # noqa: E402

PASS, FAIL = [], []


def check(name, cond, detail=""):
    (PASS if cond else FAIL).append(name)
    print(f"  {'PASS' if cond else 'FAIL'}  {name}" + (f"  ({detail})" if detail and not cond else ""))


def touch(base, rel, size=64):
    full = os.path.join(base, rel)
    os.makedirs(os.path.dirname(full), exist_ok=True)
    with open(full, "wb") as f:
        f.write(os.urandom(size))


def cli(env, *argv):
    r = subprocess.run(
        [sys.executable, "-m", "dumptruck.cli", *argv],
        capture_output=True, text=True, cwd=HERE, env={**os.environ, **env},
    )
    return r.returncode, r.stdout + r.stderr


def detection_tests(base):
    print("[detection]")
    layouts = {
        "braw": (lambda r: touch(r, "A001_08191412_C001.braw", 128), "braw"),
        "red": (lambda r: touch(r, "A001_C001_0819.RDM/A001_C001_08196M.RDC/A001_C001_001.R3D"), "red"),
        "arri": (lambda r: touch(r, "A001R2EC/A001C001_260819_R2EC.mxf"), "arri"),
        "sony_xocn": (lambda r: touch(
            r, "A001CRWE/Clip/A001C001_260822/A001C001_260822.mxf"), "sony_xocn"),
        "sony_xocn_xdroot": (lambda r: touch(
            r, "XDROOT/Clip/A001C002_260822/A001C002_260822.mxf"), "sony_xocn"),
        "p2": (lambda r: (touch(r, "CONTENTS/VIDEO/0001AB.MXF"), touch(r, "LASTCLIP.TXT", 8)), "p2"),
        "canon_crl": (lambda r: touch(
            r, "CONTENTS/CLIPS001/AA0001/AA000101.CRM"), "canon_crl"),
        "canon_crl_reel": (lambda r: touch(
            r, "CRM/REEL_007/A_0001C001_CANON.CRM"), "canon_crl"),
        "canon_xf": (lambda r: (touch(r, "CONTENTS/CLIPS001/INDEX.MIF", 8),
                                touch(r, "CONTENTS/CLIPS001/AA0001/AA000101.MXF")), "canon_xf"),
        "sony_xavc_s": (lambda r: touch(r, "PRIVATE/M4ROOT/CLIP/C0001.MP4"), "sony_xavc_s"),
        "sony_xavc": (lambda r: touch(r, "PRIVATE/XDROOT/Clip/A001C001.MXF"), "sony_xavc"),
        "gopro": (lambda r: touch(r, "DCIM/100GOPRO/GX010001.MP4"), "gopro"),
        "dji": (lambda r: (touch(r, "DCIM/100MEDIA/DJI_0001.MP4"), touch(r, "MISC/GIS/x.dat", 8)), "dji"),
        "dji_osmo": (lambda r: touch(r, "DCIM/DJI_001/DJI_0001.MP4"), "dji_osmo"),
        "canon_dcim": (lambda r: touch(r, "DCIM/100CANON/MVI_0001.MP4"), "canon_dcim"),
        "nikon_nraw": (lambda r: touch(r, "DCIM/100NCZ_9/DSC_0001.NEV"), "nikon_nraw"),
        "nikon_nraw_wrapped": (lambda r: touch(
            r, "NIKON/DCIM/100NCZ_9/DSC_0002.NEV"), "nikon_nraw"),
        "fujifilm": (lambda r: touch(r, "DCIM/100_FUJI/DSCF0001.MOV"), "fujifilm"),
        "kinefinity": (lambda r: touch(
            r, "PRJ-0002-003-A2_5D8B/PRJ-0002-003-A2_5D8B_0000001.krw"),
            "kinefinity"),
        "zcam": (lambda r: touch(r, "A001/A001C0004.MOV"), "zcam"),
        "insta360": (lambda r: touch(
            r, "DCIM/Camera01/VID_20260822_120000_00_001.insv"), "insta360"),
        "sound_devices": (lambda r: (touch(r, "SOUNDDEV/SDINFO.TXT"), touch(
            r, "09Y10M15/09Y10M15-001.WAV")), "sound_devices"),
        "sound_devices_mixpre": (lambda r: touch(
            r, "PROJECT/MixPre-032.wav"), "sound_devices"),
        "zoom_f": (lambda r: touch(r, "FOLDER01/ZOOM0001.WAV"), "zoom_f"),
        "tascam": (lambda r: touch(r, "AUDIO/TASCAM_0001S12.WAV"), "tascam"),
        "audio": (lambda r: (touch(r, "SC01/SC01_T01.wav"), touch(r, "SC01/SC01_T02.wav")), "audio"),
        "generic": (lambda r: touch(r, "random/stuff.bin"), "generic"),
    }
    for name, (builder, expect) in layouts.items():
        root = os.path.join(base, f"layout_{name}")
        os.makedirs(root)
        builder(root)
        got = cards.detect(root)
        check(f"detect {name}", got.format_id == expect, f"got {got.format_id}")
    braw = cards.detect(os.path.join(base, "layout_braw"))
    check("braw reel extracted", braw.reel_name == "A001", str(braw.reel_name))
    red = cards.detect(os.path.join(base, "layout_red"))
    check("red reel extracted", red.reel_name == "A001", str(red.reel_name))
    sony = cards.detect(os.path.join(base, "layout_sony_xocn"))
    check("Sony X-OCN reel extracted", sony.reel_name == "A001CRWE", str(sony.reel_name))
    canon_crl = cards.detect(os.path.join(base, "layout_canon_crl_reel"))
    check("Canon RAW Light reel extracted",
          canon_crl.reel_name == "REEL_007", str(canon_crl.reel_name))
    zcam = cards.detect(os.path.join(base, "layout_zcam"))
    check("Z CAM reel extracted", zcam.reel_name == "A001", str(zcam.reel_name))


def identity_tests(base):
    print("[identity + continuation]")
    env = {"DUMPTRUCK_HOME": os.path.join(base, "dthome")}
    src = os.path.join(base, "URSA_SSD")
    d1, d2 = os.path.join(base, "X9"), os.path.join(base, "BACKUP")
    os.makedirs(d1), os.makedirs(d2)
    touch(src, "A001_08191412_C001.braw", 512 * 1024)
    touch(src, "A001_08191412_C001.sidecar", 64)

    code, out = cli(env, "offload", src, d1, d2)
    check("first offload uses BRAW reel as label", code == 0 and "New Blackmagic RAW card (reel A001) -> 'A001'" in out, out[:200])
    check("card folder named by reel", os.path.isdir(os.path.join(d1, "A001")))

    touch(src, "A001_08201017_C002.braw", 256 * 1024)
    code, out = cli(env, "offload", src, d1, d2)
    check("re-insert recognized", code == 0 and "seen 1x" in out and "Continuing into existing card folder" in out, out[:300])
    check("continuation copied only the new clip", "C002.braw" in out and "== A001_08191412_C001.braw" in out, out[:400])

    code, out = cli(env, "cards")
    check("cards registry lists A001", "A001" in out and "Blackmagic RAW" in out, out[:200])

    # A DIFFERENT card whose label would collide with A001's folder
    src2 = os.path.join(base, "OTHER_CARD")
    touch(src2, "A001_09010900_C001.braw", 128 * 1024)  # also reel A001!
    code, out = cli(env, "offload", src2, d1, d2)
    check("different card, same reel name -> REFUSED", code == 2 and "REFUSED" in out, out[:300])
    code, out = cli(env, "offload", src2, d1, d2, "--label", "A001_CAM2")
    check("distinct label accepted", code == 0, out[:200])
    # The rename above is remembered, so forcing the collision needs the
    # name spelled out again.
    code, out = cli(env, "offload", src2, d1, d2, "--label", "A001", "--force-label")
    check("--force-label overrides and the copy verifies (operator's call)", code == 0, out[:300])
    check("--force-label says the two cards now share the folder",
          "now share that folder" in out, out[:400])

    # A remembered name is not a collision unless the other card's footage
    # is actually at these destinations (Joshua 2026-09-21: a blank or
    # missing card folder blocked a real A001 because a test run had used
    # the name weeks earlier on another drive). OTHER_CARD forced A001
    # above, so it owns the name now; fresh drives hold none of its files.
    d3, d4 = os.path.join(base, "FRESH_A"), os.path.join(base, "FRESH_B")
    os.makedirs(d3), os.makedirs(d4)
    src4 = os.path.join(base, "THIRD_CARD")
    touch(src4, "A001_09210900_C001.braw", 128 * 1024)  # reel A001 again
    code, out = cli(env, "offload", src4, d3, d4)
    check("remembered name with no footage at these destinations is accepted",
          code == 0 and "card name" not in out, out[:400])
    check("card folder created on the fresh drives", os.path.isdir(os.path.join(d3, "A001")))
    touch(src4, "A001_09210930_C002.braw", 64 * 1024)
    code, out = cli(env, "offload", src4, d3, d4)
    check("new owner continues on re-insert into its own folder",
          code == 0 and "Continuing into existing card folder" in out, out[:400])
    # Codex review 2026-09-21, P1: the name passing to THIRD_CARD on the
    # fresh drives must not open the other cards' A001 folder on the first
    # drives. Ownership is per folder, not per name.
    code, out = cli(env, "offload", src4, d1, d2)
    check("new owner of the name is still refused at the folder another card wrote",
          code == 2 and "REFUSED" in out and os.path.join(d1, "A001") in out, out[:400])
    code, out = cli(env, "offload", src, d1, d2)
    check("the original card still continues into its own folder",
          code == 0 and "Continuing into existing card folder" in out, out[:400])

    # An EMPTY card folder is blank too: nothing to invade.
    d5 = os.path.join(base, "FRESH_C")
    os.makedirs(os.path.join(d5, "A001"))
    src5 = os.path.join(base, "FOURTH_CARD")
    touch(src5, "A001_09211000_C001.braw", 128 * 1024)
    code, out = cli(env, "offload", src5, d5)
    check("empty card folder does not block", code == 0 and "REFUSED" not in out, out[:400])

    # A folder that holds another card's files still refuses.
    src6 = os.path.join(base, "FIFTH_CARD")
    touch(src6, "A001_09211100_C001.braw", 128 * 1024)
    code, out = cli(env, "offload", src6, d5)
    check("occupied card folder still refuses", code == 2 and "REFUSED" in out
          and "footage is in" in out, out[:400])
    check("refusal names the occupied folder", os.path.join(d5, "A001") in out, out[:400])
    code, out = cli(env, "offload", src6, d5, "--label", "A001_CAM3")
    check("distinct label still accepted", code == 0, out[:200])

    # Label memory: rename once, remembered next time
    src3 = os.path.join(base, "GOPRO_CARD")
    touch(src3, "DCIM/100GOPRO/GX010001.MP4", 128 * 1024)
    cli(env, "offload", src3, d1, "--label", "GOPRO_ROOF")
    touch(src3, "DCIM/100GOPRO/GX010002.MP4", 64 * 1024)
    code, out = cli(env, "offload", src3, d1)
    check("renamed label remembered on re-insert", code == 0 and "'GOPRO_ROOF'" in out, out[:300])


def recorder_rewrite_tests(base):
    print("[recorder-rewritten files]")
    env = {"DUMPTRUCK_HOME": os.path.join(base, "dthome_sd")}
    src = os.path.join(base, "MIXPRE")
    d1, d2 = os.path.join(base, "SD_A"), os.path.join(base, "SD_B")
    os.makedirs(d1), os.makedirs(d2)
    touch(src, "HJM/.SD_PROJECT", 1)
    touch(src, "HJM/TR-001.WAV", 64 * 1024)
    touch(src, "SOUNDDEV/SDINFO.TXT", 24)
    old = time.time() - 3600
    for rel in ("HJM/.SD_PROJECT", "HJM/TR-001.WAV", "SOUNDDEV/SDINFO.TXT"):
        os.utime(os.path.join(src, rel), (old, old))
    code, out = cli(env, "offload", src, d1, d2, "--label", "MixPre")
    check("sound card first offload", code == 0, out[:300])
    # A record written before this fix anchored SDINFO.TXT too.
    db_path = os.path.join(env["DUMPTRUCK_HOME"], "datasets.json")
    db = json.load(open(db_path))
    db["datasets"][-1]["anchors"].append(["SOUNDDEV/SDINFO.TXT", 24, int(old)])
    json.dump(db, open(db_path, "w"))
    # The recorder records again: a new take, and SDINFO.TXT rewritten.
    touch(src, "HJM/TR-002.WAV", 32 * 1024)
    with open(os.path.join(src, "SOUNDDEV/SDINFO.TXT"), "wb") as f:
        f.write(b"x" * 24)
    code, out = cli(env, "offload", src, d1, d2)
    check("topped-up recorder card continues into its own folder",
          code == 0 and "Continuing into existing card folder" in out
          and os.path.isfile(os.path.join(d1, "MixPre", "HJM", "TR-002.WAV"))
          and not os.path.exists(os.path.join(d1, "MixPre_2")), out[:400])
    # A changed recording still means a different card.
    with open(os.path.join(src, "HJM/TR-001.WAV"), "ab") as f:
        f.write(b"y")
    code, out = cli(env, "offload", src, d1, d2, "--label", "MixPre")
    check("a changed take is still not the same card", code == 2 and "REFUSED" in out, out[:400])


def camera_index_rewrite_tests(base):
    """A Sony card rewrites MEDIAPRO.XML after every clip. On a card with
    few files it used to become an anchor, so the topped-up card was a
    stranger to its own folder."""
    print("[camera-rewritten index files]")
    env = {"DUMPTRUCK_HOME": os.path.join(base, "dthome_sony")}
    src = os.path.join(base, "SONY_CARD")
    d1, d2 = os.path.join(base, "SONY_A"), os.path.join(base, "SONY_B")
    os.makedirs(d1), os.makedirs(d2)
    m4 = "PRIVATE/M4ROOT"
    rels = [f"{m4}/STATUS.BIN", f"{m4}/MEDIAPRO.XML"] + [
        f"{m4}/CLIP/C000{i}.MP4" for i in (1, 2, 3)]
    for rel in rels:
        touch(src, rel, 4096)
    old = time.time() - 3600
    for rel in rels:
        os.utime(os.path.join(src, rel), (old, old))
    code, out = cli(env, "offload", src, d1, d2, "--label", "A001")
    check("sony card first offload", code == 0, out[:300])
    # The camera shoots again: a new clip, and MEDIAPRO.XML rewritten.
    touch(src, f"{m4}/CLIP/C0004.MP4", 4096)
    touch(src, f"{m4}/MEDIAPRO.XML", 4200)
    code, out = cli(env, "offload", src, d1, d2)
    check("topped-up sony card continues into its own folder",
          code == 0 and "Continuing into existing card folder" in out
          and os.path.isfile(os.path.join(d1, "A001", m4, "CLIP", "C0004.MP4"))
          and not os.path.exists(os.path.join(d1, "A001_2")), out[:400])
    # A record written before media-first anchoring holds MEDIAPRO.XML too.
    db_path = os.path.join(env["DUMPTRUCK_HOME"], "datasets.json")
    db = json.load(open(db_path))
    db["datasets"][-1]["anchors"].append([f"{m4}/MEDIAPRO.XML", 4096, int(old)])
    json.dump(db, open(db_path, "w"))
    touch(src, f"{m4}/CLIP/C0005.MP4", 4096)
    touch(src, f"{m4}/MEDIAPRO.XML", 4300)
    code, out = cli(env, "offload", src, d1, d2)
    check("an older record with an index-file anchor still continues",
          code == 0 and "Continuing into existing card folder" in out
          and not os.path.exists(os.path.join(d1, "A001_2")), out[:400])
    # A changed clip still means a different card.
    with open(os.path.join(src, f"{m4}/CLIP/C0001.MP4"), "ab") as f:
        f.write(b"y")
    code, out = cli(env, "offload", src, d1, d2, "--label", "A001")
    check("a changed clip is still not the same card", code == 2 and "REFUSED" in out, out[:400])


def pulled_card_tests(base):
    """A card pulled mid-copy is still itself when it comes back: its retry
    goes into the folder it half-filled (soak pass, 2026-11-12)."""
    print("\n== a card pulled mid-copy ==")
    env = {"DUMPTRUCK_HOME": os.path.join(base, "home-pulled")}
    src = os.path.join(base, "PULLED_CARD")
    dest = os.path.join(base, "PULLED_DEST")
    os.makedirs(dest)
    for i in range(3):
        touch(src, f"DCIM/100MEDIA/C000{i}.MP4", 4096)
    # What the engine's bookkeeping does at the end of a failed job, with the
    # card gone by then and back afterwards. "gone" is the path missing (an
    # unplugged /Volumes card); "empty" is the path left behind as an empty
    # folder (a mount point), which used to record empty anchors.
    snippet = (
        "import os, shutil, sys, types\n"
        "from dumptruck import cards, identity\n"
        "src, dest, label, how = sys.argv[1:5]\n"
        "known, vol, start, _ = identity.identify(src)\n"
        "card = cards.detect(src)\n"
        "shutil.move(src, src + '.pulled')\n"
        "if how == 'empty': os.mkdir(src)\n"
        "result = types.SimpleNamespace(destinations=[dest], files=[], fully_verified=False)\n"
        "rec = identity.record_offload(src, label, card, result, known_id=known['id'] if known else None, vol=vol, fallback_anchors=start)\n"
        "if how == 'empty': os.rmdir(src)\n"
        "shutil.move(src + '.pulled', src)\n"
        "again = identity.identify(src)[0]\n"
        "print('anchors', len(rec['anchors']), 'KNOWN' if again and again['id'] == rec['id'] else 'STRANGER')\n")
    for how in ("empty", "gone"):
        r = subprocess.run([sys.executable, "-c", snippet, src, dest, "PULLED", how],
                           capture_output=True, text=True, cwd=HERE, env={**os.environ, **env})
        out = r.stdout + r.stderr
        check(f"a card that was unreadable at bookkeeping ({how}) keeps the anchors it started with",
              r.returncode == 0 and "anchors 3 KNOWN" in out, out[-300:])
    # The half-filled folder is its own: the retry is not refused.
    touch(dest, "PULLED/DCIM/100MEDIA/C0000.MP4", 4096)
    code, out = cli(env, "offload", src, dest, "--label", "PULLED")
    check("its retry goes into the folder it half-filled, not refused as another card's",
          code == 0 and "REFUSED" not in out and "Continuing into existing card folder" in out, out[:400])
    check("the retry finished the card", all(
        os.path.isfile(os.path.join(dest, "PULLED/DCIM/100MEDIA", f"C000{i}.MP4")) for i in range(3)))


def concurrent_record_tests(base):
    """Two jobs finishing together must both keep their card records."""
    print("\n== two jobs record at once ==")
    env = {"DUMPTRUCK_HOME": os.path.join(base, "home-concurrent")}
    src = os.path.join(base, "CONCURRENT_CARD")
    touch(src, "DCIM/100MEDIA/C0001.MP4", 4096)
    # A slow card scan, as on a real card, gives the other job time to save.
    snippet = (
        "import sys, time, types\n"
        "from dumptruck import cards, identity\n"
        "identity.volume_uuid = lambda p: None\n"
        "scan = identity.anchors\n"
        "identity.anchors = lambda *a: (time.sleep(0.01), scan(*a))[1]\n"
        "src, tag = sys.argv[1:3]\n"
        "card = cards.CardInfo('loose', 'Picked files')\n"
        "result = types.SimpleNamespace(destinations=[], files=[], fully_verified=True)\n"
        "for i in range(40):\n"
        "    identity.record_offload(src, f'{tag}{i:03d}', card, result)\n")
    procs = [subprocess.Popen([sys.executable, "-c", snippet, src, tag], cwd=HERE,
                              env={**os.environ, **env}, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, text=True) for tag in ("A", "B")]
    outs = [p.communicate()[0] for p in procs]
    db = json.load(open(os.path.join(env["DUMPTRUCK_HOME"], "datasets.json")))
    check("no card record is lost when two jobs save the registry together",
          all(p.returncode == 0 for p in procs) and len(db["datasets"]) == 80,
          f"{len(db['datasets'])} of 80 kept; {''.join(outs)[-300:]}")


def corrupt_registry_tests(base):
    """A registry that cannot be read is set aside and the operator is told,
    through the job's own warnings, since the app hides engine stderr."""
    print("\n== an unreadable card registry ==")
    notice = "list of known cards could not be read"
    for name, bad in (("bad-utf8", b"\xff\xfe{"), ("list", b"[]"),
                      ("wrong-datasets", b'{"datasets": {}}')):
        home = os.path.join(base, f"home-corrupt-{name}")
        os.makedirs(home)
        env = {"DUMPTRUCK_HOME": home}
        with open(os.path.join(home, "datasets.json"), "wb") as f:
            f.write(bad)
        src = os.path.join(base, f"CORRUPT_{name}")
        dest = os.path.join(base, f"CORRUPT_DEST_{name}")
        os.makedirs(dest)
        touch(src, "DCIM/100MEDIA/C0001.MP4", 4096)
        code, out = cli(env, "inspect", src)
        try:
            info = json.loads(next(line for line in out.splitlines() if line.startswith("{")))
        except (ValueError, StopIteration):
            info = {}
        check(f"inspect survives a {name} registry and says it was reset",
              code == 0 and notice in (info.get("registry_notice") or "")
              and not info.get("warnings")  # not counted as an uncopyable item
              and any(n.startswith("datasets.json.corrupt-") for n in os.listdir(home)),
              out[-300:])
        code, out = cli(env, "offload", src, dest, "--json")
        events = [json.loads(line) for line in out.splitlines() if line.startswith("{")]
        check(f"the next job after a {name} registry warns about the reset",
              code == 0 and any(e.get("event") == "source_warning" and notice in e.get("message", "")
                                for e in events), out[-300:])
        touch(src, "DCIM/100MEDIA/C0002.MP4", 4096)
        code, out = cli(env, "offload", src, dest, "--json")
        check(f"the job after that does not repeat it ({name})",
              code == 0 and notice not in out, out[-300:])


def verification_identity_tests(base):
    """Changing a clip after it was read cannot produce a clean verify."""
    import contextlib
    import io
    from pathlib import Path
    from unittest.mock import patch
    from dumptruck import cli as driver, hasher

    print("\n== identities during Verify Old Copies ==")
    src = Path(base, "verify-source")
    dest = Path(base, "verify-dest")
    dest.mkdir()
    # Both a sealed .mhl and media under ascmhl_camera can be legitimate
    # card content, even though the completeness walk ignores sidecars.
    names = ["a.mhl", "ascmhl_camera/proof.bin", "clips/A.mov", "z.mov"]
    for name in names:
        touch(src, name)
    code, out = cli({"DUMPTRUCK_HOME": os.path.join(base, "verify-home")},
                    "offload", str(src), str(dest), "--label", "CHECK",
                    "--no-report", "--no-source-verify")
    check("verify fixture sealed", code == 0, out[-500:])
    if code:
        return
    root = dest / "CHECK"
    real_hash = hasher.hash_file_at

    def verify(change=None):
        reads = []

        def at_last_file(fd, rel, *args, **kwargs):
            reads.append(rel)
            if change and rel == "z.mov":
                change()
            return real_hash(fd, rel, *args, **kwargs)

        output = io.StringIO()
        with patch.object(hasher, "hash_file_at", at_last_file), contextlib.redirect_stdout(output):
            code = driver.main(["verify", str(root), "--allow-new", "--json"])
        summary = json.loads(output.getvalue())
        return code, summary, reads

    code, result, reads = verify()
    check("stable verify hashes each clip once, including sealed sidecars",
          code == 0 and result["passed"] == len(names) and reads == names, str(result))

    for rel, operation in [("clips/A.mov", "remove"), ("clips/A.mov", "overwrite"),
                           ("a.mhl", "replace"), ("ascmhl_camera/proof.bin", "remove")]:
        clip = root / rel
        original, previous = clip.read_bytes(), clip.stat()
        changed = bytes(b ^ 255 for b in original)
        moved = root / "moved.bin"

        def change():
            if operation == "remove":
                clip.rename(moved)
            elif operation == "overwrite":
                clip.write_bytes(changed)
                os.utime(clip, ns=(previous.st_atime_ns, previous.st_mtime_ns + 2_000_000_000))
            else:
                moved.write_bytes(changed)
                os.utime(moved, ns=(previous.st_atime_ns, previous.st_mtime_ns))
                os.replace(moved, clip)

        code, result, reads = verify(change)
        category = "missing" if operation == "remove" else "unverifiable"
        check(f"verify withdraws the pass if we {operation} {rel} during a later hash",
              code == 1 and result["passed"] == len(names) - 1
              and result[category] == [rel] and reads == names,
              str(result))
        if moved.exists():
            moved.rename(clip)
        else:
            clip.write_bytes(original)

    code, result, reads = verify()
    check("a quiet recheck after restoring all clips verifies the copy",
          code == 0 and result["passed"] == len(names), str(result))


def source_release_tests(base):
    """The public source export refuses a file list that forgets a source file."""
    from pathlib import Path
    print("\n== public source list completeness ==")
    sys.path.insert(0, os.path.join(HERE, "packaging"))
    import make_source_release as msr
    repo = os.path.join(base, "srcrel")
    touch(repo, "dumptruck/a.py")
    touch(repo, "DumptruckApp/Sources/X.swift")
    subprocess.run(["git", "init", "-q", repo], check=True)
    try:
        msr.check_complete(repo, {"dumptruck/a.py"})
        refused, detail = False, ""
    except ValueError as error:
        refused, detail = True, str(error)
    check("source export refuses a forgotten Swift file", refused and "X.swift" in detail, detail)
    try:
        msr.check_complete(repo, {"dumptruck/a.py", "DumptruckApp/Sources/X.swift"})
        refused, detail = False, ""
    except ValueError as error:
        refused, detail = True, str(error)
    check("source export refuses a listed file that is not committed", refused and "not committed" in detail, detail)
    subprocess.run(["git", "-C", repo, "add", "-A"], check=True)
    try:
        msr.check_complete(repo, {"dumptruck/a.py", "DumptruckApp/Sources/X.swift"})
        ok = True
    except ValueError:
        ok = False
    check("source export accepts a complete list", ok)
    listed = Path(repo) / "public-source-files.txt"
    listed.write_text("dumptruck/a.py\nDumptruckApp/Sources/X.swift\n")
    stage = Path(base) / "bundled-engine"
    msr.stage_engine(stage, Path(repo), listed)
    check("DMG staging uses only the reviewed engine modules",
          list(stage.iterdir()) == [stage / "a.py"]
          and (stage / "a.py").read_bytes() == (Path(repo) / "dumptruck/a.py").read_bytes())
    for name, linked in (("local_only.py", False), ("a.py", True)):
        path = Path(repo) / "dumptruck" / name
        if linked:
            path.unlink()
            path.symlink_to(listed)
        else:
            path.write_text("local work in progress")
        dest = Path(base) / ("refuse-" + name)
        try:
            msr.stage_engine(dest, Path(repo), listed)
            refused = False
        except ValueError:
            refused = True
        check("DMG staging refuses " + ("a linked module" if linked else "an unlisted module"),
              refused and not dest.exists())
        path.unlink()


def signing_tests():
    print("\n== release signing ==")
    # No keychain or network access. Exercise the same preflight both
    # recipes run before a developer can mistake a local build for a release.
    script = '''
        set -euo pipefail
        security() { return 0; }
        source packaging/release_signing.sh
        pick_signing_identity
    '''
    for mode, identity, ok in [("0", "-", True), ("1", "-", False),
                               ("1", "Developer ID Application: Example", True),
                               ("yes", "Developer ID Application: Example", False)]:
        test = subprocess.run(["/bin/bash", "-c", script], cwd=HERE, capture_output=True,
                              env=dict(os.environ, DUMPTRUCK_NOTARIZE=mode,
                                       DUMPTRUCK_SIGN_IDENTITY=identity))
        check(f"notarize={mode}, identity={identity}, allowed={ok}", (test.returncode == 0) == ok)


def formula_version_tests():
    """Both Homebrew formulas name the engine's current version."""
    print("\n== formula versions ==")
    from dumptruck import __version__, PROTOCOL_VERSION
    want_ver = f'version "{__version__}"'
    want_out = f'dumptruck {__version__} (protocol {PROTOCOL_VERSION})'
    for rel in ("packaging/dumptruck.rb", "packaging/public/dumptruck.rb"):
        path = os.path.join(HERE, rel)
        if not os.path.exists(path):  # an exported tree has no private formula
            continue
        text = open(path).read()
        check(f"{rel} has {want_ver}", want_ver in text)
        check(f"{rel} test asserts {want_out}", want_out in text)


def main():
    base = os.path.realpath(tempfile.mkdtemp(prefix="dumptruck-cards-"))
    print(f"arena: {base}\n")
    detection_tests(base)
    identity_tests(base)
    recorder_rewrite_tests(base)
    camera_index_rewrite_tests(base)
    pulled_card_tests(base)
    concurrent_record_tests(base)
    corrupt_registry_tests(base)
    verification_identity_tests(base)
    source_release_tests(base)
    signing_tests()
    formula_version_tests()
    print(f"\n{'='*50}\n{len(PASS)} passed, {len(FAIL)} failed")
    if FAIL:
        print("FAILED:", *FAIL, sep="\n  - ")
    shutil.rmtree(base, ignore_errors=True)
    return 1 if FAIL else 0


if __name__ == "__main__":
    sys.exit(main())
