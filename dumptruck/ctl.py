"""dumptruck-ctl: drive the running Dumptruck app from a shell or an agent.

  Offload
    capabilities                              commands and options the running app understands
    status [--all]                            volumes, bench, jobs, eject answers
    events [--after CURSOR] [--follow]        job changes, one JSON object per line
    stage SOURCE... [--label NAME] | stage-files FILE... [--add] | label NAME | reread | unstage
    add-dest PATH... | add-folder FOLDER | remove-dest PATH | clear-dests | last-dests
    mirror FOLDER | clear-mirror              /Volumes/X9/Raws, X9/Raws, or a folder in the staged drive
    batch [list | add PATH... | label CARD NAME | remove CARD | clear --confirm | recheck | start]
    preset [list | apply NAME | save NAME [--replace] | delete NAME --confirm]
    start [--wait SECONDS] [--verify fast|full] | continue      --wait is for the card read, not the copy
  Jobs
    job JOB [--messages] | messages JOB --out FILE [--overwrite]
    wait JOB [--timeout SECONDS] [--accept-copied] [--events]
    pause JOB|--all | resume JOB|--all | stop JOB --confirm | retry JOB [--settings current|saved]
    queue [list | hold | release | earlier JOB | later JOB | remove JOB]
    eject-check VOLUME | eject VOLUME [--confirm | --force] | eject-dumped
  Sign-off
    approve JOB qc|editorial --by NAME --confirm
    review JOB                                read the card and copies again so sign-off can go on
  Shoot Day
    project [--name N] [--day DATE|today] [--copies 2|3] [--qc on|off] [--editorial on|off]
            [--fps RATE|clip] [--archive FOLDER|off]
    rolls [--day DATE|all] [--issues | --pending-approvals] [--csv FILE] | roll ROLL
    expect ROLL... [--unit UNIT] | unexpect ROLL | received ROLL
    handoff ROLL --to NAME | card-return ROLL --to NAME | roll-note ROLL [--unit U] [--notes TEXT]
    backup [list | sources ROLL | add ROLL [--from FOLDER] | retry BACKUP | cancel BACKUP --confirm | check]
  Clips and checks
    clips [QUERY] [--roll ROLL] [--project NAME] [--day DATE] [--flagged | --issues] [--page N] | clip CLIP
    clip-note CLIP [--notes TEXT] [--flag on|off]
    check-clip CLIP | check-roll ROLL [--quick] [--copy FOLDER] | reread-clip CLIP | reread-roll ROLL
    check-drive FOLDER | repair ROLL_FOLDER --from FOLDER --confirm | verify-copy FOLDER
    task [NAME] [--id ID] | stop-task NAME [--id ID]     clips, drive, review or verify
  Records and app
    history [--search TEXT] [--status S] [--when W] [--from DATE] [--to DATE] [--csv FILE]
    wrap-report JOB... --out FOLDER
    settings [NAME [VALUE]] | test-webhook | test-engine
    update [status | check | download [--image DMG] | cancel | hide | install --confirm]
    recovery-check | new-history --confirm
    raw '{"command": "status"}'

Every command goes through the same app code as the button it stands for,
so jobs started here show in the window, Job History and the verdicts, and
a refusal prints the reason the window would show. JOB is a job id (or its
first 8+ characters) or a card label. ROLL is a roll id or label; --day and
--project pick another day or project. CLIP is a clip id or a file name.
Clip commands search all days and projects unless you limit them with
--project, --day or --roll. These limits also apply to an exact id.

approve signs for the person named with --by. An agent may run it only after
that person has said they approve that card. The log records that the
sign-off came from the command line.

Checks that read media print their progress and end with the result. Use
--no-wait to return at once, then `task` to read the result.

Three things stay in the window: typing the webhook secret, accepting the
camera makers' terms and playing clips.

Exit codes: 0 done, 1 refused or a check found a problem (the reason is
printed), 2 usage, 3 the app is not answering, 4 `wait` timed out, 5 `wait`
ended on a clean COPIED · NOT VERIFIED (Fast mode; `--accept-copied` makes
that 0), 130 interrupted with Ctrl-C. `--json` prints the app's reply as is and
goes before or after COMMAND. The reply `--timeout` goes before COMMAND.

The socket: --socket, else $DUMPTRUCK_CONTROL_SOCKET, else
$DUMPTRUCK_HOME/control.sock, else
~/Library/Application Support/Dumptruck/control.sock. Standard library only,
so any python3 runs it.
"""

import argparse
import datetime
import json
import math
import os
import socket
import struct
import sys
import time
from threading import TIMEOUT_MAX

EXIT_OK, EXIT_REFUSED, EXIT_USAGE, EXIT_UNREACHABLE, EXIT_TIMEOUT, EXIT_COPIED = 0, 1, 2, 3, 4, 5
EXIT_INTERRUPTED = 130


def default_socket_path(env=None):
    env = os.environ if env is None else env
    if env.get("DUMPTRUCK_CONTROL_SOCKET"):
        return env["DUMPTRUCK_CONTROL_SOCKET"]
    if env.get("DUMPTRUCK_HOME"):
        return os.path.join(env["DUMPTRUCK_HOME"], "control.sock")
    return os.path.expanduser("~/Library/Application Support/Dumptruck/control.sock")


class Unreachable(Exception):
    pass


def _peer_uid(sock):
    """The uid of whoever listens on a connected Unix socket (macOS
    LOCAL_PEERCRED), or None where that cannot be read."""
    if sys.platform != "darwin":
        return None
    try:
        raw = sock.getsockopt(0, 1, 76)  # SOL_LOCAL, LOCAL_PEERCRED -> struct xucred
        return struct.unpack_from("II", raw)[1]
    except OSError:
        return None


def request(path, payload, timeout=90.0):
    """Send one request, return the reply as a dict."""
    data = (json.dumps(payload) + "\n").encode("utf-8")
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    deadline = time.monotonic() + timeout

    def set_remaining():
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise socket.timeout()
        sock.settimeout(remaining)

    try:
        set_remaining()
        try:
            sock.connect(path)
        except socket.timeout:
            raise  # TimeoutError is an OSError; leave it to the timeout message below
        except (FileNotFoundError, ConnectionRefusedError) as exc:
            raise Unreachable(
                f"Dumptruck is not answering on {path} ({exc.strerror}). "
                "Is the app running? If it is, its control socket did not start; "
                "Settings > Engine says why. A QA copy listens under its DUMPTRUCK_HOME.") from exc
        except OSError as exc:
            why = exc.strerror or str(exc)
            if len(os.fsencode(path)) > 103:
                why = ("the socket path is longer than macOS allows (103 bytes); "
                       "set DUMPTRUCK_CONTROL_SOCKET to a shorter path")
            raise Unreachable(f"Cannot reach Dumptruck on {path} ({why}).") from exc
        # The app checks who connects to it; check who answers too, so another
        # user's listener at a shared path cannot report a false verdict.
        owner = _peer_uid(sock)
        if owner is not None and owner != os.getuid():
            raise Unreachable(
                f"Something run by another user (uid {owner}) answers on {path}, not your Dumptruck. "
                "Move the socket to a folder only you can write to (unset DUMPTRUCK_CONTROL_SOCKET "
                "to use the default).")
        set_remaining()
        sock.sendall(data)
        chunks = []
        while True:
            set_remaining()
            chunk = sock.recv(65536)
            if not chunk:
                break
            chunks.append(chunk)
            if chunk.endswith(b"\n"):
                break
    except socket.timeout as exc:
        raise Unreachable(f"Dumptruck did not answer within {timeout:g} seconds.") from exc
    except (BrokenPipeError, ConnectionResetError) as exc:
        raise Unreachable("Dumptruck closed the connection before answering.") from exc
    finally:
        sock.close()
    raw = b"".join(chunks).strip()
    if not raw:
        raise Unreachable("Dumptruck closed the connection without answering.")
    try:
        return json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise Unreachable(f"Something on {path} answered, but not with Dumptruck's JSON. "
                          "Is another program using this socket?") from exc


def path_arg(value):
    """Paths are resolved here, against the caller's directory; a bare word
    is a volume name ("B001") and goes to the app as is."""
    if value.startswith("~"):
        return os.path.expanduser(value)
    if value.startswith("/"):
        return value
    if "/" in value or value.startswith("."):
        return os.path.abspath(value)
    return value


def mirror_arg(value):
    """A mirrored folder: absolute and ~ paths as usual, ./ and ../ against
    the caller's directory, and anything else as typed. The app reads
    "X9/Raws/11232026" as a folder on the drive named X9, or
    "Raws/11232026" as a folder inside the one staged destination drive."""
    if value.startswith("~"):
        return os.path.expanduser(value)
    if value.startswith("/"):
        return value
    if value.startswith("./") or value.startswith("../") or value in (".", ".."):
        return os.path.abspath(value)
    return value


# ---------------------------------------------------------------- printing

def _size(n):
    if n is None:
        return "?"
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if abs(n) < 1000 or unit == "TB":
            return f"{n:.0f} {unit}" if unit == "B" else f"{n:.1f} {unit}"
        n /= 1000.0
    return str(n)


def job_line(job):
    head = f"{job['label']}  [{job['id'][:8]}]  "
    if job.get("running"):
        line = head + job["activity"]
        if job.get("bytesTotal"):
            pct = int(round(100 * job.get("progress", 0)))
            line += f"  {pct}%  {_size(job.get('bytesDone'))} of {_size(job['bytesTotal'])}"
        speed = job.get("bytesPerSecond")
        if speed:
            line += f"  {_size(speed)}/s"
    else:
        # The recorded verdict may predate a copy change, or still be
        # awaiting the app's final check. Show the live state first.
        message = job.get("liveClearanceNote")
        if not message and job.get("verdictCurrent") is False:
            message = job.get("verdictWithdrawn") or "Clearance is no longer current."
            message = "KEEP CARD · " + message
        line = head + (message or job["verdictLine"])
        if not message:
            if job.get("keepCardNote"):
                line += "  " + job["keepCardNote"]
            elif (job.get("verdict") in ("verified", "verified_attention", "unverified")
                    and "KEEP CARD" not in line):
                line += "  Keep the card."
    if job.get("mediaWarning"):
        line += "  " + job["mediaWarning"]
    if job.get("verifyMode") == "fast":
        line += "  [fast: size check only]"
    lanes = job.get("perDestination") or []
    if lanes:
        parts = []
        for lane in lanes:
            text = f"{lane['root']}: {lane['filesVerified']} verified"
            if lane.get("sizeOnly"):
                text += f", {lane['sizeOnly']} size-checked"
            if lane.get("filesTrusted"):
                text += f", {lane['filesTrusted']} trusted"
            if lane.get("filesFailed"):
                text += f", {lane['filesFailed']} FAILED"
            parts.append(text)
        line += "\n      " + "\n      ".join(parts)
    if job.get("failure"):
        line += f"\n      {job['failure']}"
        if job.get("nextStep"):
            line += f" {job['nextStep']}"
    if job.get("retryRefusal"):
        line += f"\n      retry refused: {job['retryRefusal']}"
    return line


def print_job(job):
    """One job with its sign-offs and messages."""
    print(job_line(job))
    for reason in job.get("keepReasons", []):
        print(f"  reason: {reason}")
    if job.get("rules"):
        print(f"  {job.get('project') or 'No project'}, {job.get('day')}: {job['rules']}")
    for item in job.get("approvals", []):
        print(f"  {item['kind']} approved by {item['reviewer']} at {item['at']}")
    if job.get("pendingApprovals"):
        print(f"  waiting for: {', '.join(job['pendingApprovals'])}")
    if job.get("approvalRefusal"):
        print(f"  sign-off: {job['approvalRefusal']}")
        print(f"  review: {job.get('reviewRefusal') or 'ready to check (dumptruck-ctl review)'}")
    for item in job.get("messages", []):
        print(f"  {item['severity']}: {item['text']}")
    for key, name in (("receiptPath", "receipt"), ("reportPath", "report")):
        if job.get(key):
            print(f"  {name}: {job[key]}")


def print_batch(cards):
    for card in cards:
        size = f"  {_size(card['bytes'])}" if card.get("bytes") is not None else ""
        print(f"  {card.get('label') or '-'}  {card['path']}{size}  {card['status']}")
        if card.get("note"):
            print(f"      {card['note']}")


def print_roll(roll):
    mark = "!" if roll.get("issue") else " "
    print(f"{mark} {roll['label']}  [{roll['id'][:8]}]  {roll['day']}  {roll['unit']}  {roll['status']}"
          + (f"  {roll['copies']} drives  {_size(roll['bytes'])}" if roll.get("run") else ""))
    if roll.get("pendingApprovals"):
        print(f"      waiting for: {', '.join(roll['pendingApprovals'])}")
    for item in roll.get("unfinishedBackups", []):
        print(f"      archive copy: {item['state']} {item.get('message', '')}".rstrip())
    if "log" not in roll:
        return
    for folder in roll.get("folders", []):
        print(f"      {folder}")
    if roll.get("notes"):
        print(f"      notes: {roll['notes']}")
    if roll.get("cardReturnRefusal"):
        print(f"      card return: {roll['cardReturnRefusal']}")
    for entry in roll["log"]:
        print(f"      {entry['at']}  {entry['by']}: {entry['text']}")


def print_project(project):
    archive = project.get("archive")
    print(f"project: {project['name'] or '-'}")
    print(f"shoot day: {project['day']}" + (" (today)" if project.get("usesToday") else ""))
    print(f"verified drives needed: {project['copies']}")
    print(f"picture and sound QC: {'required' if project['qc'] else 'off'}")
    print(f"editorial sign-off: {'required' if project['editorial'] else 'off'}")
    print(f"frame rate: {project.get('fps') or 'from each clip'}")
    print("archive folder: " + (f"{archive['path']} ({'connected' if archive['connected'] else 'not connected'})"
                                if archive else "off"))


def print_backups(items):
    for item in items:
        print(f"{item['label']}  [{item['id'][:8]}]  {item['day']}  {item['state']}  {item['folder']}")
        if item.get("source"):
            reason = f" ({item['sourceReason']})" if item.get("sourceReason") else ""
            print(f"      From {item['source']}{reason}")
        if item.get("concurrent"):
            print("      Started alongside another transfer on separate drives.")
        if item.get("waitReason"):
            print(f"      {item['waitReason']}")
        if item.get("message") and item["message"] != item["folder"]:
            print(f"      {item['message']}")
    if not items:
        print("No archive copies.")


def _offload_time(clip):
    try:
        return f"  offloaded {datetime.datetime.fromisoformat(clip['generated']).astimezone():%H:%M}"
    except (KeyError, TypeError, ValueError):
        return ""


def print_clips(found, page):
    for clip in found["rows"]:
        # A roll offloaded twice lists its clips twice; the time tells them apart.
        when = _offload_time(clip) if clip.get("repeated") else ""
        flag = "  flagged" if clip["flagged"] else ""
        print(f"{clip['relative']}  [{clip['id']}]  {clip['label']}{when}  {_size(clip['bytes'])}  "
              f"{clip['status'] or 'not checked'}{flag}")
    pages = max(1, -(-found["total"] // found["pageSize"]))
    print(f"{found['total']} clips, page {page} of {pages}")
    if found.get("skipped"):
        print(f"{found['skipped']} receipts could not be read.")


def print_clip(details):
    clip = details["clip"]
    print(f"{clip['relative']}  [{clip['id']}]")
    for line in (f"{clip['day']}  {clip['project']}  {clip['label']}", clip["spec"],
                 "  ".join(filter(None, (clip["camera"], clip["reel"], clip["timecode"], _size(clip["bytes"]))))):
        if line.strip():
            print(f"  {line}")
    print(f"  check: {clip['status'] or 'not checked'}"
          + (f" ({details['checked']}, {details['checkedPath']})" if details.get("checked") else ""))
    for finding in details["findings"]:
        print(f"      {finding}")
    if details["suspects"]:
        print(f"  damaged clips on this roll: {details['suspects']} (reread-clip or reread-roll checks the card)")
    print(f"  flagged: {'yes' if clip['flagged'] else 'no'}")
    if details["notes"]:
        print(f"  notes: {details['notes']}")
    for copy in details["copies"]:
        kind = "archive" if copy["secondary"] else "copy"
        other = "" if copy["run"] == clip["run"] else "  (same file, another roll)"
        print(f"  {kind}: {copy['path']}  {'connected' if copy['online'] else 'offline'}{other}")


def print_task(task):
    if task.get("running"):
        print(f"{task['name']}: running  {task.get('detail', '')}".rstrip())
        if task.get("id"):
            print(f"  dumptruck-ctl task {task['name']} --id {task['id']}")
        return
    if not task.get("id"):
        print(f"{task['name']}: not run")
        return
    if task.get("result"):
        print(task["result"])
    for roll in task.get("rolls", []):
        print(f"  {'ok ' if roll['clean'] else 'BAD'} {roll['path']}  {roll['matched']} matched")
        for issue in roll["issues"]:
            print(f"      {issue}")
        if roll.get("issuesTruncated"):
            print(f"      Showing part of the list. {roll['issueCount']} issues in all.")
        if roll["canRepair"] and not roll["clean"]:
            print("      dumptruck-ctl repair can restore it from another copy")
    for line in task.get("problems", []) + task.get("issues", []):
        print(f"  {line}")
    if task.get("issuesTruncated"):
        print(f"  Showing part of the list. {task['issueCount']} issues in all.")
    if task.get("recoveryFolder"):
        print(f"  replaced files: {task['recoveryFolder']}")
    for path in task.get("reports", []):
        print(f"  {path}")
    if task.get("error"):
        print(task["error"], file=sys.stderr)


def print_update(update):
    print(f"installed: {update['current'] or '?'}")
    print(f"available: {update.get('available', '-')}")
    print(f"state: {update['phase']}")
    if update.get("available") and update.get("blocker"):
        print(f"install: {update['blocker']}")


def print_details(reply):
    """Whatever a reply carries besides its message."""
    if "commands" in reply:
        print(f"Protocol {reply['protocol']}")
        print("App commands: " + ", ".join(reply["commands"]))
        print("Features: " + ", ".join(reply["features"]))
    if reply.get("batch"):
        print_batch(reply["batch"])
    for roll in reply.get("rolls", []):
        print_roll(roll)
    if reply.get("roll"):
        print_roll(reply["roll"])
    if reply.get("project") and isinstance(reply["project"], dict):
        print_project(reply["project"])
    if "backups" in reply:
        print_backups(reply["backups"])
    for source in reply.get("backupSources", []):
        prefix = "Recommended" if source["recommended"] else "Available"
        detail = source.get("reason") or source.get("detail")
        print(f"{prefix}  {source['path']}" + (f"  ({detail})" if detail else ""))
    if reply.get("clips"):
        print_clips(reply["clips"], reply.get("page", 1))
    if reply.get("clip"):
        print_clip(reply["clip"])
    for preset in reply.get("presets", []):
        print(f"{preset['name']}  {preset['project'] or 'no project'}  {preset['verify']}  "
              + ", ".join(preset["destinations"] + preset["extraFolders"])
              + (f"  into {preset['mirrorFolder']}" if preset["mirrorFolder"] else ""))
    for item in reply.get("settings", []):
        print(f"{item['name']}: {item['value'] or '-'}    {item['about']} ({item['values']})")
    for task in reply.get("tasks", []) + ([reply["task"]] if reply.get("task") else []):
        print_task(task)
    if reply.get("update"):
        print_update(reply["update"])
    for key in ("html", "pdf"):
        if reply.get(key):
            print(reply[key])


def print_status(state, show_all):
    app = state["app"]
    print(f"Dumptruck {app.get('version', '?')} (pid {app.get('pid')}, {app.get('bundleID')}, "
          f"protocol {app.get('protocol', '?')})")
    for key, label in (("journalError", "journal"), ("engineError", "engine"),
                       ("recoveryBlocked", "recovery"), ("shootDayError", "shoot day"),
                       ("lastSetupError", "last refusal"), ("lastEjectError", "eject"),
                       ("destinationsRemovedNotice", "destinations"),
                       ("updateAvailable", "newer version")):
        if app.get(key):
            print(f"  {label}: {app[key]}")
    print("\nVolumes")
    for vol in state["volumes"]:
        role = f"  <{vol['role']}>" if vol.get("role") else ""
        eject = vol["eject"]
        if not eject.get("offered"):
            ej = "no eject"
        elif eject.get("oneClick"):
            ej = "ejects on one click"
            hold = eject.get("hold") or {}
            if hold.get("kind") == "verified_not_safe":
                ej += f". {hold.get('summary', '')}"
        else:
            hold = eject.get("hold") or {}
            needs = hold.get("needs")
            ej = f"eject asks first: {hold.get('summary', '')}" + (f"; needs --{needs}" if needs else "")
        print(f"  {vol['name']}  {vol['path']}  {_size(vol.get('freeBytes'))} free{role}  ({ej})")
    bench = state["bench"]
    print("\nBench")
    print(f"  source: {bench.get('source', '-')}")
    print(f"  card name: {bench.get('label') or '-'}")
    dests = bench.get("destinations") or []
    print(f"  destinations: {', '.join(dests) if dests else '-'}")
    if bench.get("mirrorFolder"):
        print(f"  mirrored folder: {bench['mirrorFolder']}")
    print_card_folders(bench)
    if bench.get("stagedRetry"):
        print(f"  staged retry: {bench['stagedRetry']} ({bench.get('retrySettings')} settings)")
    if bench.get("continues"):
        print(f"  card seen before: `continue` uses {', '.join(bench['continues']['folders'])}")
        missing = bench["continues"].get("missing")
        if missing:
            print(f"  not connected: {missing} earlier {'location' if missing == 1 else 'locations'} for this card")
    if bench.get("batch"):
        print("  batch:")
        print_batch(bench["batch"])
    for key in ("batchError", "batchNotice"):
        if bench.get(key):
            print(f"  batch: {bench[key]}")
    if bench.get("startBlockedReason"):
        print(f"  start: {bench['startBlockedReason']}")
    else:
        print("  start: ready")
    if app.get("dispatchPaused"):
        print("  queue: on hold")
    jobs = state["jobs"]
    shown = jobs if show_all else [j for j in jobs if j.get("running")] + \
        [j for j in jobs if not j.get("running")][:10]
    print(f"\nJobs ({len(jobs)})")
    for job in shown:
        print("  " + job_line(job))
    if len(shown) < len(jobs):
        print(f"  … {len(jobs) - len(shown)} older; --all lists them")


def print_card_folders(bench):
    folders = bench.get("cardFolders") or []
    if folders:
        head = "card lands in" if bench.get("cardFoldersResolved") else "card lands in (preview)"
        print(f"  {head}: " + folders[0])
        for folder in folders[1:]:
            print(" " * (len(head) + 4) + folder)
    if bench.get("cardFoldersNote"):
        print(f"  note: {bench['cardFoldersNote']}")
    for warning in bench.get("warnings", []):
        print(f"  note: {warning}")


# ---------------------------------------------------------------- commands

def _on(value):
    if value not in ("on", "off"):
        raise argparse.ArgumentTypeError("on or off")
    return value == "on"


def file_arg(value):
    """A file on this Mac, resolved against the caller's directory."""
    return os.path.abspath(os.path.expanduser(value))


def _given(args, **keys):
    """The options the caller set, under the names the app reads."""
    return {name: getattr(args, attr) for name, attr in keys.items() if getattr(args, attr) is not None}


def build_parser():
    parser = argparse.ArgumentParser(
        prog="dumptruck-ctl", description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter,
        usage="dumptruck-ctl [--socket PATH] [--json] [--timeout SECONDS] COMMAND ...")
    parser.add_argument("--socket", default=None, help="control socket path")
    parser.add_argument("--json", action="store_true", help="print the app's JSON reply")
    parser.add_argument("--timeout", type=float, default=None,
                        help="seconds to wait for a reply (default 90; 900 for sign-off and wrap reports)")
    sub = parser.add_subparsers(dest="cmd", required=True, metavar="COMMAND")

    def command(name, help_text, make, into=sub, **defaults):
        p = into.add_parser(name, help=help_text, description=help_text)
        # SUPPRESS keeps a --json given before COMMAND.
        p.add_argument("--json", action="store_true", default=argparse.SUPPRESS, help="print the app's JSON reply")
        p.set_defaults(make=make, **defaults)
        return p

    def group(name, help_text, first):
        """A command with actions; without one it lists."""
        p = command(name, help_text, lambda a: first)
        return p.add_subparsers(dest="action", metavar="ACTION")

    def confirm(p, help_text="yes, do it"):
        p.add_argument("--confirm", action="store_true", help=help_text)

    def job(p):
        p.add_argument("job", help="job id or card label")

    # Offload
    command("capabilities", "list the running app's commands and features", lambda a: {"command": "capabilities"})
    p = command("status", "volumes, bench, jobs, eject answers", lambda a: {"command": "status"})
    p.add_argument("--all", action="store_true", help="list every job, not the last 10")
    p = command("events", "read queue and job changes as JSON lines. Never use progress to clear a card.",
                lambda a: dict({"command": "events"}, **_given(a, after="after")))
    p.add_argument("--after", metavar="CURSOR", help="resume after the last complete line you processed")
    p.add_argument("--follow", action="store_true", help="keep reading, including after a disconnect")

    def places(values):
        """One path is staged alone; several together, like a selection on the shelf."""
        found = [path_arg(v) for v in values]
        return {"path": found[0]} if len(found) == 1 else {"paths": found}

    p = command("stage", "stage a source card or folder; several go to the batch",
                lambda a: dict({"command": "stage-source"}, **places(a.source), **_given(a, label="label")))
    p.add_argument("source", nargs="+", metavar="SOURCE")
    p.add_argument("--label", help="card name, for one source")
    p = command("stage-files", "stage files as the source",
                lambda a: {"command": "stage-files", "paths": [file_arg(f) for f in a.files], "add": a.add})
    p.add_argument("files", nargs="+", metavar="FILE")
    p.add_argument("--add", action="store_true", help="keep the staged source and add these beside it")
    p = command("label", "set the staged card's name", lambda a: {"command": "set-label", "label": a.name})
    p.add_argument("name")
    command("reread", "re-read the staged card", lambda a: {"command": "reread-source"})
    command("unstage", "remove the staged source", lambda a: {"command": "clear-source"})
    p = command("add-dest", "add destination drives or folders",
                lambda a: dict({"command": "stage-destination"}, **places(a.path)))
    p.add_argument("path", nargs="+", metavar="PATH")
    p = command("add-folder", "also copy to another folder on a drive that is already a destination",
                lambda a: {"command": "add-extra-folder", "path": path_arg(a.path)})
    p.add_argument("path", metavar="FOLDER")
    p = command("remove-dest", "remove a destination",
                lambda a: {"command": "remove-destination", "path": path_arg(a.path)})
    p.add_argument("path")
    command("clear-dests", "remove every destination", lambda a: {"command": "clear-destinations"})
    command("last-dests", "use the last destinations again", lambda a: {"command": "use-last-destinations"})
    p = command("mirror", "mirror this folder to every destination: /Volumes/X9/Raws, "
                "X9/Raws (drive name first), or Raws (inside the one staged drive)",
                lambda a: {"command": "set-mirror-folder", "path": mirror_arg(a.folder)})
    p.add_argument("folder")
    command("clear-mirror", "copy to the top of each destination", lambda a: {"command": "clear-mirror-folder"})

    batch = group("batch", "several cards at once", {"command": "batch"})
    command("list", "the cards in the batch", lambda a: {"command": "batch"}, batch)
    p = command("add", "add cards or folders",
                lambda a: {"command": "batch", "action": "add", "paths": [path_arg(v) for v in a.paths]}, batch)
    p.add_argument("paths", nargs="+", metavar="PATH")
    p = command("label", "name a card in the batch",
                lambda a: {"command": "batch", "action": "label", "card": path_arg(a.card), "label": a.name}, batch)
    p.add_argument("card")
    p.add_argument("name")
    p = command("remove", "remove a card from the batch",
                lambda a: {"command": "batch", "action": "remove", "card": path_arg(a.card)}, batch)
    p.add_argument("card")
    confirm(command("clear", "empty the batch (needs --confirm)",
                    lambda a: {"command": "batch", "action": "clear", "confirm": a.confirm}, batch))
    command("recheck", "read the cards again", lambda a: {"command": "batch", "action": "recheck"}, batch)

    preset = group("preset", "saved destinations and settings", {"command": "presets"})
    command("list", "the saved presets", lambda a: {"command": "presets"}, preset)
    p = command("apply", "use a preset", lambda a: {"command": "apply-preset", "preset": a.name}, preset)
    p.add_argument("name")
    p = command("save", "save the current destinations and settings",
                lambda a: {"command": "save-preset", "preset": a.name, "replace": a.replace}, preset)
    p.add_argument("name")
    p.add_argument("--replace", action="store_true", help="save over a preset with this name")
    p = command("delete", "delete a preset (needs --confirm)",
                lambda a: {"command": "delete-preset", "preset": a.name, "confirm": a.confirm}, preset)
    p.add_argument("name")
    confirm(p)

    for p in (command("start", "press Start", lambda a: dict({"command": "start"}, **_given(a, verify="verify"))),
              command("start", "start the batch and leave the other staged card",
                      lambda a: dict({"command": "start", "batch": True}, **_given(a, verify="verify")), batch)):
        p.add_argument("--wait", dest="start_wait", type=float, default=0.0, metavar="SECONDS",
                       help="retry for up to SECONDS while a card is still being read; "
                       "it does not wait for the copy (use wait JOB)")
        p.add_argument("--verify", choices=["fast", "full"],
                       help="this run only: fast (size check, ends COPIED · NOT VERIFIED) or full; "
                       "the saved Verification setting is not changed")
    command("continue", "copy a card seen before into its earlier folders", lambda a: {"command": "continue-card"})

    # Jobs
    p = command("job", "one job's state", lambda a: {"command": "job", "job": a.job, "messages": a.messages})
    job(p)
    p.add_argument("--messages", action="store_true", help="every message, not the last 20")
    p = command("messages", "save all of a job's messages to a text file", lambda a: {
        "command": "export-messages", "job": a.job, "file": file_arg(a.out), "overwrite": a.overwrite})
    job(p)
    p.add_argument("--out", required=True, metavar="FILE", help="where to save it")
    p.add_argument("--overwrite", action="store_true", help="replace the file")
    p = command("wait", "wait for a job to finish; exit 0 when verified, 5 on a clean Fast-mode copy", None)
    job(p)
    p.add_argument("--timeout", dest="wait_timeout", type=float, default=0.0,
                   help="give up after SECONDS (default: never)")
    p.add_argument("--interval", type=float, default=2.0)
    p.add_argument("--events", action="store_true",
                   help="stream a JSON line for each progress update and one final result with exitCode")
    p.add_argument("--accept-copied", action="store_true",
                   help="exit 0 on a clean COPIED · NOT VERIFIED (Fast mode) too")
    for name in ("pause", "resume"):
        p = command(name, f"{name} a running transfer",
                    lambda a: {"command": a.cmd, "all": True} if a.all else {"command": a.cmd, "job": a.job})
        which = p.add_mutually_exclusive_group(required=True)
        which.add_argument("job", nargs="?", help="job id or card label")
        which.add_argument("--all", action="store_true", help="every transfer")
    p = command("stop", "stop a transfer (needs --confirm)",
                lambda a: {"command": "stop", "job": a.job, "confirm": a.confirm})
    job(p)
    confirm(p, "yes, stop it")
    p = command("retry", "the Retry or Copy Again button of a finished job",
                lambda a: dict({"command": "stage-retry", "job": a.job}, **_given(a, settings="settings")))
    job(p)
    p.add_argument("--settings", choices=["current", "saved"])
    queue = group("queue", "waiting transfers", {"command": "queue"})
    command("list", "the waiting transfers", lambda a: {"command": "queue"}, queue)
    command("hold", "hold waiting transfers", lambda a: {"command": "queue", "action": "hold"}, queue)
    command("release", "start waiting transfers again", lambda a: {"command": "queue", "action": "release"}, queue)
    for name in ("earlier", "later"):
        p = command(name, f"move a waiting transfer {name}",
                    lambda a: {"command": "queue", "action": a.action, "job": a.job}, queue)
        job(p)
    job(command("remove", "remove a waiting transfer from the queue",
                lambda a: {"command": "queue", "action": "remove", "job": a.job}, queue))
    p = command("eject-check", "what Eject would do, without ejecting",
                lambda a: {"command": "eject-check", "volume": a.volume})
    p.add_argument("volume")
    p = command("eject", "eject a volume", lambda a: {"command": "eject", "volume": a.volume,
                                                      "confirm": a.confirm, "force": a.force})
    p.add_argument("volume")
    confirm(p, "eject past a warning when no copy is in progress (a Fast-mode or "
            "failed run, a card not SAFE TO CLEAR)")
    p.add_argument("--force", action="store_true",
                   help="eject while a transfer is reading or writing it, which can damage that copy")
    command("eject-dumped", "eject every offloaded card that is SAFE TO CLEAR",
            lambda a: {"command": "eject-dumped"})

    # Sign-off
    p = command("approve", "record a sign-off for the person named with --by. Run it only after that person "
                "has said they approve this card. The last sign-off can release the card and eject it.",
                lambda a: {"command": "approve", "job": a.job, "kind": a.kind, "reviewer": a.by,
                           "confirm": a.confirm}, reply=900.0)
    job(p)
    p.add_argument("kind", choices=["qc", "editorial"])
    p.add_argument("--by", required=True, metavar="NAME", help="who approved the card")
    confirm(p, "yes, that person approved this card")

    def check(name, help_text, make):
        p = command(name, help_text, make, polls=True)
        p.add_argument("--no-wait", action="store_true", help="return at once; `task` reads the result")
        return p

    def roll(p, many=False):
        if many:
            p.add_argument("rolls", nargs="+", metavar="ROLL")
        else:
            p.add_argument("roll", help="roll id or label")
        p.add_argument("--day", help="YYYY-MM-DD or today (default: the active shoot day)")
        p.add_argument("--project", help="project name (default: the active project)")

    def about(a, **more):
        return dict({"roll": a.roll}, **_given(a, day="day", project="project"), **more)

    p = check("review", "read the card and every copy again so a paused sign-off can go on",
              lambda a: {"command": "review", "job": a.job})
    job(p)

    # Shoot Day
    p = command("project", "show or change the active project's rules",
                lambda a: dict({"command": "project"}, **_given(
                    a, name="name", day="day", copies="copies", qc="qc", editorial="editorial", fps="fps"),
                    **({"archive": path_arg(a.archive)} if a.archive else {})))
    p.add_argument("--name", help="make this the active project")
    p.add_argument("--day", help="shoot day: YYYY-MM-DD, or today to follow the calendar")
    p.add_argument("--copies", type=int, choices=[2, 3], help="verified drives a card needs")
    p.add_argument("--qc", type=_on, metavar="on|off", help="require picture and sound QC")
    p.add_argument("--editorial", type=_on, metavar="on|off", help="require editorial sign-off")
    p.add_argument("--fps", help="expected frame rate, or clip for each clip's own rate")
    p.add_argument("--archive", metavar="FOLDER|off", help="folder for automatic archive copies")
    p = command("rolls", "the roll call", lambda a: dict(
        {"command": "rolls", "issues": a.issues, "pendingApprovals": a.pending_approvals, "overwrite": a.overwrite}, **_given(a, day="day", project="project"),
        **({"csv": file_arg(a.csv)} if a.csv else {})))
    p.add_argument("--day", help="YYYY-MM-DD, today or all (default: the active shoot day)")
    p.add_argument("--project", help="project name (default: the active project)")
    filters = p.add_mutually_exclusive_group()
    filters.add_argument("--issues", action="store_true", help="only rolls that need attention")
    filters.add_argument("--pending-approvals", action="store_true", help="verified whole cards that still need sign-off")
    p.add_argument("--csv", metavar="FILE", help="save the list as CSV")
    p.add_argument("--overwrite", action="store_true", help="replace the CSV file")
    roll(command("roll", "one roll and its log", lambda a: dict({"command": "roll"}, **about(a))))
    p = command("expect", "add expected rolls", lambda a: dict(
        {"command": "expect-rolls", "names": a.rolls}, **_given(a, unit="unit", day="day", project="project")))
    roll(p, many=True)
    p.add_argument("--unit", help="unit (default: Camera A)")
    roll(command("unexpect", "remove an expected roll",
                 lambda a: dict({"command": "remove-expected"}, **about(a))))
    roll(command("received", "mark an expected roll received",
                 lambda a: dict({"command": "mark-received"}, **about(a))))
    p = command("handoff", "log a drive handoff", lambda a: dict({"command": "hand-off"}, **about(a, to=a.to)))
    roll(p)
    p.add_argument("--to", required=True, metavar="NAME")
    p = command("card-return", "log a cleared card going back to camera",
                lambda a: dict({"command": "return-card"}, **about(a, to=a.to)))
    roll(p)
    p.add_argument("--to", required=True, metavar="NAME")
    p = command("roll-note", "change a roll's unit or notes",
                lambda a: dict({"command": "roll-details"}, **about(a), **_given(a, unit="unit", notes="notes")))
    roll(p)
    p.add_argument("--unit")
    p.add_argument("--notes")
    backup = group("backup", "archive copies", {"command": "backups"})
    command("list", "queued and finished archive copies", lambda a: {"command": "backups"}, backup)
    roll(command("sources", "show connected verified sources for an archive copy",
                 lambda a: dict({"command": "backup-sources"}, **about(a)), backup))
    def add_backup(a):
        payload = {"command": "add-backup", **about(a)}
        if a.source is not None:
            payload["from"] = file_arg(a.source)
        return payload

    p = command("add", "queue an archive copy of a verified roll", add_backup, backup)
    roll(p)
    p.add_argument("--from", dest="source", metavar="FOLDER",
                   help="use this exact roll folder from backup sources instead of the recommended copy")
    p = command("retry", "queue a failed or cancelled archive copy again",
                lambda a: {"command": "retry-backup", "backup": a.backup}, backup)
    p.add_argument("backup", help="archive copy id or roll label")
    p = command("cancel", "cancel an archive copy (needs --confirm)",
                lambda a: {"command": "cancel-backup", "backup": a.backup, "confirm": a.confirm}, backup)
    p.add_argument("backup", help="archive copy id or roll label")
    confirm(p)
    command("check", "look for the archive drives now", lambda a: {"command": "check-backup-connections"}, backup)

    # Clips and checks
    def clip(p):
        p.add_argument("clip", help="clip id or file name")
        p.add_argument("--roll", help="look for the name on this roll only")
        p.add_argument("--day", help="the roll's shoot day")
        p.add_argument("--project", help="the roll's project")

    def which(a, **more):
        return dict({"clip": a.clip}, **_given(a, roll="roll", day="day", project="project"), **more)

    p = command("clips", "search the clip list", lambda a: dict(
        {"command": "clips", "query": a.query, "flagged": a.flagged, "issues": a.issues, "page": a.page},
        **_given(a, roll="roll", day="day", project="project")))
    p.add_argument("query", nargs="?", default="")
    p.add_argument("--roll", help="only this roll")
    p.add_argument("--day", help="the roll's shoot day")
    p.add_argument("--project", help="the roll's project")
    some = p.add_mutually_exclusive_group()
    some.add_argument("--flagged", action="store_true", help="only flagged clips")
    some.add_argument("--issues", action="store_true", help="only clips with QC issues")
    p.add_argument("--page", type=int, default=1)
    clip(command("clip", "one clip and its copies", lambda a: dict({"command": "clip"}, **which(a))))
    p = command("clip-note", "save a clip's notes or flag; what you leave out stays the same",
                lambda a: dict({"command": "clip-note"}, **which(a), **_given(a, notes="notes", flag="flag")))
    clip(p)
    p.add_argument("--notes")
    p.add_argument("--flag", type=_on, metavar="on|off")
    p = check("check-clip", "check one clip's file, picture and sound", lambda a: dict(
        {"command": "check-clips"}, **which(a), **({"copy": path_arg(a.copy)} if a.copy else {})))
    clip(p)
    p.add_argument("--copy", metavar="PATH", help="check this copy (default: the first mounted one)")
    p = check("check-roll", "check every clip on a roll",
              lambda a: dict({"command": "check-clips", "quick": a.quick}, **about(a),
                             **({"copy": path_arg(a.copy)} if a.copy else {})))
    roll(p)
    p.add_argument("--copy", metavar="FOLDER", help="check the roll in this folder (default: the first mounted copy)")
    p.add_argument("--quick", action="store_true", help="only look for damaged frames in ProRes clips")
    clip(check("reread-clip", "read a damaged clip from the card again; exit 0 when the card matches the copy",
               lambda a: dict({"command": "check-clips", "card": True}, **which(a))))
    roll(check("reread-roll", "read a roll's damaged clips from the card again; exit 0 when the card matches the copy",
               lambda a: dict({"command": "check-clips", "card": True}, **about(a))))
    p = check("check-drive", "check every roll in a folder or on a drive against its saved checksums",
              lambda a: {"command": "check-drive", "path": path_arg(a.path)})
    p.add_argument("path", metavar="FOLDER")
    p = check("repair", "restore a damaged roll from another copy (after check-drive; needs --confirm)",
              lambda a: {"command": "repair-roll", "path": path_arg(a.path), "from": path_arg(a.donor),
                         "confirm": a.confirm})
    p.add_argument("path", metavar="ROLL_FOLDER")
    p.add_argument("--from", dest="donor", required=True, metavar="FOLDER", help="another copy of the same roll")
    confirm(p)
    p = check("verify-copy", "verify one card folder against its saved checksums",
              lambda a: {"command": "verify-copy", "path": path_arg(a.path)})
    p.add_argument("path", metavar="FOLDER")
    tasks = ["clips", "drive", "review", "verify"]
    for name, help_text in (("task", "show running or last checks"), ("stop-task", "stop a check")):
        p = command(name, help_text, lambda a: dict({"command": a.cmd}, **_given(a, name="name", id="id")))
        p.add_argument("name", nargs="?" if name == "task" else None, choices=tasks)
        p.add_argument("--id", help="only this run (task.id from --no-wait --json)")

    # Records and app
    p = command("history", "search job history", lambda a: dict(
        {"command": "history", "overwrite": a.overwrite},
        **_given(a, search="search", status="status", when="when", to="to", sort="sort", **{"from": "since"}),
        **({"csv": file_arg(a.csv)} if a.csv else {})))
    p.add_argument("--search")
    p.add_argument("--status", choices=["all", "safe", "verified", "attention", "live"])
    p.add_argument("--when", choices=["all", "today", "24h", "7d", "30d"])
    p.add_argument("--from", dest="since", metavar="DATE", help="first day, YYYY-MM-DD")
    p.add_argument("--to", metavar="DATE", help="last day, YYYY-MM-DD")
    p.add_argument("--sort", choices=["newest", "oldest", "name", "name-reversed", "size"])
    p.add_argument("--csv", metavar="FILE", help="save the list as CSV")
    p.add_argument("--overwrite", action="store_true", help="replace the CSV file")
    p = command("wrap-report", "one report for several cards", lambda a: {
        "command": "wrap-report", "jobs": a.jobs, "folder": file_arg(a.out)}, reply=900.0)
    p.add_argument("jobs", nargs="+", metavar="JOB")
    p.add_argument("--out", required=True, metavar="FOLDER", help="where to save it")
    p = command("settings", "show or change settings", lambda a: dict(
        {"command": "settings"}, **_given(a, name="name"),
        **({} if a.value is None else {"value": path_arg(a.value) if a.name == "engine" else a.value})))
    p.add_argument("name", nargs="?")
    p.add_argument("value", nargs="?")
    command("test-webhook", "send a test webhook", lambda a: {"command": "test-webhook"})
    command("test-engine", "ask the engine for its version", lambda a: {"command": "test-engine"})
    update = group("update", "newer versions", {"command": "update"})
    command("status", "the installed and available versions", lambda a: {"command": "update"}, update)
    command("check", "ask GitHub for a newer version", lambda a: {"command": "update", "action": "check"}, update)
    p = command("download", "download and check the update", lambda a: dict(
        {"command": "update", "action": "download"}, **({"image": file_arg(a.image)} if a.image else {})), update)
    p.add_argument("--image", metavar="DMG", help="use this disk image instead of downloading (private build)")
    command("cancel", "cancel or discard the update", lambda a: {"command": "update", "action": "cancel"}, update)
    command("hide", "hide this version's notice", lambda a: {"command": "update", "action": "hide"}, update)
    p = command("install", "install the update and reopen Dumptruck (needs --confirm)",
                lambda a: {"command": "update", "action": "install", "confirm": a.confirm}, update)
    confirm(p)
    command("recovery-check", "check again whether an interrupted copy has ended",
            lambda a: {"command": "recovery-check"})
    p = command("new-history", "replace a job history that cannot be read (needs --confirm)",
                lambda a: {"command": "new-history", "confirm": a.confirm})
    confirm(p)
    p = command("raw", "send a raw JSON request", lambda a: json.loads(a.payload))
    p.add_argument("payload")
    return parser


def report(args, reply):
    if args.json:
        print(json.dumps(reply, indent=2, sort_keys=True))
    elif not reply.get("ok"):
        print(f"refused: {reply.get('error')}", file=sys.stderr)
    elif args.cmd == "status":
        print_status(reply["state"], args.all)
    elif args.cmd == "job":
        print_job(reply["job"])
    else:
        if reply.get("message", "done"):
            print(reply.get("message", "done"))
        elif args.cmd == "batch" and reply.get("batch") == []:
            print("The batch is empty.")
        elif args.cmd == "preset" and reply.get("presets") == []:
            print("No presets are saved.")
        if reply.get("note"):
            print(f"note: {reply['note']}")
        if args.cmd in ("add-dest", "add-folder", "last-dests", "stage", "stage-files", "label",
                        "preset") and reply.get("bench"):
            print_card_folders(reply["bench"])
        for job in reply.get("jobs", []):
            print("  " + job_line(job))
        print_details(reply)
    return EXIT_OK if reply.get("ok") else EXIT_REFUSED


def run_check(args, path, reply):
    """Follow a check to its end. Exit 0 only when it found nothing wrong."""
    task, last = reply["task"], None
    if not args.json:
        print(reply["message"], flush=True)
    try:
        while task.get("running"):
            time.sleep(0.5)
            reply = request(path, {"command": "task", "name": task["name"], "id": task["id"]}, args.timeout)
            if not reply.get("ok"):
                return report(args, reply)
            task = reply["task"]
            line = task.get("detail")
            if line and line != last and not args.json:
                print(line, flush=True)
                last = line
    except KeyboardInterrupt:
        print(f"\nThe check is still running. Stop it with dumptruck-ctl stop-task {task['name']} --id {task['id']}", file=sys.stderr)
        return EXIT_INTERRUPTED
    if args.json:
        print(json.dumps(reply, indent=2, sort_keys=True))
    else:
        print_task(task)
    return EXIT_OK if task.get("clean") else EXIT_REFUSED


def run_download(args, path, reply):
    while (reply.get("update") or {}).get("phase") in ("downloading", "verifying", "cancelling"):
        time.sleep(1.0)
        reply = request(path, {"command": "update"}, args.timeout)
    code = report(args, reply)
    return code if (reply.get("update") or {}).get("phase") == "ready" else EXIT_REFUSED


def _progress(job):
    # While a check is pending the job may still carry a previous verdict.
    # Expose counts and activity, never a provisional clearance.
    return {key: job[key] for key in (
        "id", "label", "phase", "activity", "running", "paused", "stopRequested",
        "progress", "bytesTotal", "bytesDone", "filesTotal", "filesCopied",
        "filesSkipped", "filesFailed", "clearanceChecking") if key in job}


def _wait_result(args, code, **details):
    if getattr(args, "events", False):
        print(json.dumps({"event": "result", "exitCode": code, "ok": code == EXIT_OK, **details}),
              flush=True)
    return code


def run_wait(args, path):
    deadline = time.monotonic() + args.wait_timeout if args.wait_timeout > 0 else None
    last = None
    # Resolve the label once: a retry shares its card label with the run it
    # replaces, and every later poll must read the same run.
    job_id, reply = args.job, None
    state = "waiting for a reply"
    while True:
        budget = args.timeout if deadline is None else min(args.timeout, deadline - time.monotonic())
        if budget <= 0:
            break
        try:
            current = request(path, {"command": "job", "job": job_id}, budget)
        except Unreachable as exc:
            if deadline is not None and isinstance(exc.__cause__, socket.timeout) and time.monotonic() >= deadline:
                break
            raise
        if deadline is not None and time.monotonic() >= deadline:
            break
        reply = current
        if not reply.get("ok"):
            if args.events:
                return _wait_result(args, EXIT_REFUSED, error=reply.get("error", "Job unavailable."))
            return report(args, reply)
        job = reply["job"]
        job_id = job["id"]
        # A verified run is still being settled while the app rechecks its
        # copies: that check can withdraw clearance.
        checking = not job.get("running") and job.get("clearanceChecking")
        if not job.get("running") and not checking:
            if args.json:
                print(json.dumps(reply, indent=2, sort_keys=True))
            elif not args.events:
                print(job_line(job))
            if (job.get("verdict") in ("verified", "safe_to_clear")
                    and not job.get("needsAttention")
                    and not job.get("verdictWithdrawn")
                    # The card left the workbench before its copies were rechecked.
                    and not job.get("clearanceCheckAbandoned")):
                return _wait_result(args, EXIT_OK, job=job)
            if job.get("copiedClean"):
                if not args.accept_copied and not args.json and not args.events:
                    print("copied, not verified (exit 5; --accept-copied counts this as done)",
                          file=sys.stderr)
                return _wait_result(args, EXIT_OK if args.accept_copied else EXIT_COPIED, job=job)
            return _wait_result(args, EXIT_REFUSED, job=job)
        if args.events:
            progress = _progress(job)
            if last != progress:
                print(json.dumps({"event": "progress", "job": progress}), flush=True)
                last = progress
        elif not args.json:
            line = f"{job['label']} Checking copies. Keep the card." if checking else job_line(job).split("\n")[0]
            if line != last:
                print(line, flush=True)
                last = line
        state = "checking copies" if checking else job["activity"]
        pause = max(0.2, args.interval)
        if deadline is not None:
            pause = min(pause, max(0, deadline - time.monotonic()))
        time.sleep(pause)

    reason = f"{reply['job']['label']} is still {state}" if reply else state
    message = f"Wait timed out. {reason}."
    if args.json:
        print(json.dumps({**(reply or {}), "ok": False, "error": message}, indent=2, sort_keys=True))
    print(message, file=sys.stderr)
    return _wait_result(args, EXIT_TIMEOUT, error=message, **({"job": last} if args.events and last else {}))


def run_events(args, path):
    payload = args.make(args)
    disconnected = False
    while True:
        try:
            reply = request(path, payload, args.timeout)
        except Unreachable as exc:
            if not args.follow or "after" not in payload:
                raise
            if not disconnected:
                print(f"{exc} Retrying from the last cursor.", file=sys.stderr)
            disconnected = True
            time.sleep(1)
            continue
        disconnected = False
        if not isinstance(reply, dict) or not isinstance(reply.get("ok"), bool):
            raise Unreachable("Dumptruck did not return an events reply.")
        if not reply["ok"]:
            print(f"refused: {reply.get('error', 'events unavailable')}", file=sys.stderr)
            return EXIT_REFUSED
        events = reply.get("events")
        if not isinstance(events, list) or ("after" not in payload and not events):
            raise Unreachable("Dumptruck did not return an events list.")
        for event in events:
            if not isinstance(event, dict) or not isinstance(event.get("cursor"), str) or not event["cursor"]:
                raise Unreachable("Dumptruck returned an event without a cursor.")
            try:
                print(json.dumps(event, separators=(",", ":")), flush=True)
            except BrokenPipeError:
                # The consumer stopped reading (for example, head -n 1).
                # Don't retry the socket or flush this partial line again at exit.
                if sys.stdout is sys.__stdout__:
                    with open(os.devnull, "wb") as sink:
                        os.dup2(sink.fileno(), sys.stdout.fileno())
                return EXIT_OK
            payload["after"] = event["cursor"]
        if not args.follow:
            return EXIT_OK
        time.sleep(1)


def _empty(args):
    """The first argument given as "", such as an unset shell variable. The app
    would read it as left out and act on something else."""
    may = {"query", "notes", "value", "search", "label"}
    if args.cmd == "label" or getattr(args, "action", None) == "label":
        may.add("name")
    for name, value in vars(args).items():
        values = value if isinstance(value, list) else [value]
        if name not in may and any(isinstance(v, str) and not v.strip() for v in values):
            return name
    return None


def main(argv=None):
    parser = build_parser()
    args = parser.parse_args(argv)
    empty = _empty(args)
    if empty:
        # "--copy", or the plain name of an argument without dashes.
        flag = {"donor": "from", "since": "from"}.get(empty, empty)
        given = argv if argv is not None else sys.argv[1:]
        parser.error(f"{'--' if any(str(v).split('=')[0] == '--' + flag for v in given) else ''}{flag} cannot be empty")
    if args.cmd == "wait" and args.events and args.json:
        parser.error("Choose --events for a stream or --json for a single reply.")
    if args.cmd == "task" and args.id is not None and not args.name:
        parser.error("--id needs the check name")
    if args.timeout is None:
        args.timeout = getattr(args, "reply", 90.0)
    for attr, flag in (("timeout", "--timeout"), ("wait_timeout", "wait --timeout"),
                       ("start_wait", "--wait"), ("interval", "--interval")):
        value = getattr(args, attr, 0)
        if not math.isfinite(value) or value < 0 or value > TIMEOUT_MAX or (attr == "timeout" and value == 0):
            parser.error(f"{flag} needs a valid duration in seconds")
    path = args.socket or default_socket_path()
    if path == "off":
        # The app reads "off" as no socket at all; it is not a path to try.
        message = "The control socket is turned off (DUMPTRUCK_CONTROL_SOCKET=off)."
        print(message, file=sys.stderr)
        return _wait_result(args, EXIT_UNREACHABLE, error=message)
    try:
        if args.cmd == "events":
            return run_events(args, path)
        if args.cmd == "wait":
            return run_wait(args, path)
        try:
            payload = args.make(args)
        except json.JSONDecodeError as exc:
            print(f"raw: not JSON ({exc})", file=sys.stderr)
            return EXIT_USAGE
        # An older app accepts these commands but ignores the newer limits.
        # Never send the action if we can't verify it will honor them.
        required = set()
        if args.cmd == "stop-task" and args.id is not None:
            required.add("stopTaskByID")
        if getattr(args, "pending_approvals", False):
            required.add("pendingApprovals")
        if (hasattr(args, "clip") or hasattr(args, "roll") or args.cmd == "clips") and (
                "project" in payload or "day" in payload):
            required.add("clipScope")
        if isinstance(payload, dict) and payload.get("command") == "add-backup" and "from" in payload:
            required.add("backupSource")
        if required:
            app = request(path, {"command": "capabilities"}, args.timeout)
            features = app.get("features")
            if not app.get("ok") or not isinstance(features, list) or not all(name in features for name in required):
                return report(args, {"ok": False, "error": "The running app doesn't support this option. "
                                     "Open the matching version of Dumptruck and try again."})
        reply = request(path, payload, args.timeout)
        if getattr(args, "start_wait", 0) > 0:
            deadline = time.monotonic() + args.start_wait
            bench = reply.get("bench")
            if bench:
                # Pin the cards and their destinations from the same first
                # reply, so a retry cannot copy another card, or copy to
                # drives picked after the command ran.
                payload = dict(payload, expectSession=bench.get("session") or "",
                               expectBatch=[card["id"] for card in bench.get("batch", [])],
                               expectDestinations=bench.get("destinations", []),
                               expectMirrorFolder=bench.get("mirrorFolder") or "",
                               expectExtraFolders=bench.get("extraFolders", []),
                               expectPins=reply.get("pins"))
            while not reply.get("ok") and reply.get("retryable"):
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    break
                time.sleep(min(1.0, remaining))
                if time.monotonic() >= deadline:
                    break
                reply = request(path, payload, args.timeout)
        if reply.get("ok") and getattr(args, "polls", False) and not args.no_wait:
            return run_check(args, path, reply)
        if reply.get("ok") and args.cmd == "update" and args.action == "download":
            return run_download(args, path, reply)
        return report(args, reply)
    except Unreachable as exc:
        print(str(exc), file=sys.stderr)
        return _wait_result(args, EXIT_UNREACHABLE, error=str(exc))
    except KeyboardInterrupt:
        print("\nStopped waiting. The transfer goes on; dumptruck-ctl stop JOB --confirm ends it." if args.cmd == "wait"
              else "\nInterrupted. The app may still be working; check dumptruck-ctl status.", file=sys.stderr)
        return _wait_result(args, EXIT_INTERRUPTED, error="Stopped waiting.")


if __name__ == "__main__":
    sys.exit(main())
