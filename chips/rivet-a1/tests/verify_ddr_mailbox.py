#!/usr/bin/env python3
"""Summarize Runtime's same-fit DDR mailbox net-delay capture; never launch a tool."""

import argparse
from decimal import Decimal
import hashlib
import json
from pathlib import Path
import re
import sys


REVISION = "LongsPeak_Role"
DEVICE = "10AX115N3F40E2SG"
CORNERS = ("2_slow_950mv_100c", "2_slow_950mv_0c", "MIN_fast_950mv_100c", "MIN_fast_950mv_0c")
DIRECTIONS = {"request": 537, "response": 512}
SIGNALS = tuple(f"{direction}_{end}" for direction in DIRECTIONS for end in ("hold", "capture"))
BRIDGE = "rivet_a1_ddr:ddr_bridge"
LIMIT = Decimal("5.000")
HEADER = ["Name", "Slack", "Required", "Actual", "From", "To", "Type"]
TCL = Path(__file__).with_name("capture_ddr_mailbox.tcl").resolve()


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def bind(path):
    return {"path": str(path), "sha256": digest(path)}


def same_fit(project, capture):
    fit_args = ["--read_settings_files=on", "--write_settings_files=off", REVISION, "-c", REVISION]
    output = project / "output_files"
    cof = project / "make_rpd.cof"
    pof, rpd = (output / f"{REVISION}.{suffix}" for suffix in ("pof", "rpd"))
    expected = [
        ("quartus_fit", fit_args),
        ("quartus_asm", fit_args),
        ("quartus_cpf", ["-c", str(cof)]),
        ("quartus_cpf", ["-c", str(pof), str(rpd), "-o", "rpd_little_endian=on"]),
        ("quartus_sta", ["-t", str(TCL), str(capture)]),
    ]
    tools = {name for name, _ in expected}
    commands = json.loads((project / "native-commands.json").read_text())["commands"]
    # The five relevant commands must belong to one uninterrupted native Fit/image/capture chain.
    # Ordinary STA passes between Fit and Assembler do not change the fitted design.
    chain = []
    for row in commands:
        tool, *args = row["argv"]
        name = Path(tool).name
        if row["cwd"] != str(project):
            continue
        if chain and name == "quartus_map":
            raise ValueError("Map ran after the captured Fit")
        if (name not in tools or (not chain and name == "quartus_fit" and "--plan" in args)
                or (name == "quartus_sta" and str(TCL) not in args)):
            continue
        require(len(chain) < len(expected) and (name, args) == expected[len(chain)],
                f"unexpected command in same-fit chain: {row['argv']}")
        execution = row["execution"]
        require(row["exit_code"] == execution["exit_code"] == 0 and execution["status"] == "passed"
                and execution["process_scope_settled"] is True, f"unsettled or failed native command: {name}")
        log_path = Path(row["log"]).resolve(strict=True)
        require(log_path.parent == project and digest(log_path) == row["log_sha256"],
                f"native log not bound to this fit: {log_path}")
        chain.append(row)
    require(len(chain) == len(expected), "missing Fit/Assembler/CPF/TimeQuest native command receipt")
    require(len({Path(row["argv"][0]).parent for row in chain}) == 1, "Quartus launcher directories differ")
    log = Path(chain[-1]["log"]).read_text()
    require("Info: Version 17.1.0 Build 590" in log, "capture did not use Quartus 17.1 Build 590")
    require(not re.search(r"(?im)^\s*Error(?:\s*\(|:)|post-synthesis netlist|post-map netlist", log),
            "TimeQuest reported an error or post-fit fallback; inspect the native log")

    fit = output / f"{REVISION}.fit.summary"
    fit_summary = fit.read_text()
    require("Fitter Status : Successful" in fit_summary and f"Revision Name : {REVISION}" in fit_summary
            and f"Device : {DEVICE}" in fit_summary, "fitted summary does not match the prepared project")
    require(rpd.stat().st_size == 134217728, "missing complete 128 MiB RPD from the captured fit")
    manifest = project.parents[1] / "input-capture" / "manifest.json"
    return {
        "revision": REVISION,
        "device": DEVICE,
        "input_capture": bind(manifest),
        "qpf": bind(project / f"{REVISION}.qpf"),
        "qsf": bind(project / f"{REVISION}.qsf"),
        "fit_summary": bind(fit),
        "cof": bind(cof),
        "sof": bind(output / f"{REVISION}.sof"),
        "pof": bind(pof),
        "rpd": bind(rpd),
        "rpd_size_bytes": rpd.stat().st_size,
        "capture_tcl": bind(TCL),
        "validator": bind(Path(__file__).resolve()),
        "timequest_launcher": bind(Path(chain[-1]["argv"][0])),
        "native_commands": chain,
    }


def inventory(path, project):
    fit, *rows = path.read_text(encoding="utf-8").splitlines()
    require(fit.split("\t") == ["fit", str(project), REVISION, DEVICE], "endpoint inventory is from another fit")
    per_corner = {}
    endpoints = None
    for row in rows:
        field, value = row.split("\t")
        if field == "corner":
            require(value in CORNERS and value not in per_corner, f"unexpected or repeated corner {value}")
            endpoints = per_corner[value] = {signal: set() for signal in SIGNALS}
        else:
            require(endpoints is not None and field in SIGNALS, f"invalid inventory row: {row}")
            require(value not in endpoints[field], f"repeated {field} endpoint: {value}")
            endpoints[field].add(value)
    require(set(per_corner) == set(CORNERS), "endpoint inventory does not include all four corners")
    return per_corner


def bits(names, signal, width):
    pattern = re.compile(rf"(?:.*\|)?{BRIDGE}\|{signal}\[(\d+)\](?:~DUPLICATE(?:_\d+)?)?")
    found = {}
    for name in sorted(names):
        match = pattern.fullmatch(name)
        require(match is not None, f"unexpected fitted {signal} name: {name}")
        found[name] = int(match[1])
    expected, actual = set(range(width)), set(found.values())
    require(actual == expected, f"{signal}: {len(actual)}/{width} bits, missing {sorted(expected - actual)}, "
            f"unexpected {sorted(actual - expected)}")
    return found


def time_ns(value):
    require(re.fullmatch(r"[+-]?\d+(?:\.\d+)?(?: ns)?", value), f"not a measured time in ns: {value!r}")
    return Decimal(value.removesuffix(" ns"))


def summarize(path, endpoints):
    analyses = {}
    active = None
    saw_header = False
    for line in path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not (line.startswith(";") and line.endswith(";")):
            continue
        cells = [cell.strip() for cell in line[1:-1].split(";")]
        if cells == HEADER:
            saw_header = True
            active = None
            continue
        if not saw_header or len(cells) != len(HEADER):
            continue
        name, slack, required, actual, source, sink, kind = cells
        if name == "set_net_delay":
            active = None
            for direction in DIRECTIONS:
                if BRIDGE in source and BRIDGE in sink and (
                    f"{direction}_hold" in source and f"{direction}_capture" in sink
                ):
                    require(direction not in analyses, f"duplicate {direction} set_net_delay analysis")
                    active = direction
                    analyses[direction] = (time_ns(required), time_ns(actual), time_ns(slack), kind, [])
        elif active is not None:
            require(name == "--", f"unexpected {active} net-delay detail row: {cells}")
            analyses[active][-1].append((source, sink, time_ns(required), time_ns(actual), time_ns(slack), kind))

    require(saw_header and set(analyses) == set(DIRECTIONS), "missing native request/response set_net_delay analyses")
    result = {}
    for direction, width in DIRECTIONS.items():
        launch = bits(endpoints[f"{direction}_hold"], f"{direction}_hold", width)
        latch = bits(endpoints[f"{direction}_capture"], f"{direction}_capture", width)
        bound, worst, margin, kind, paths = analyses[direction]
        require(bound == LIMIT and kind == "max", f"{direction}: expected a {LIMIT} ns max net-delay bound")
        require(paths, f"{direction}: constraint selected no measured routed paths")
        for source, sink, required, actual, slack, kind in paths:
            require(source in launch and sink in latch and launch[source] == latch[sink],
                    f"{direction}: unexpected routed pair {source} -> {sink}")
            require(kind == "max" and required == LIMIT and actual > 0 and slack == LIMIT - actual,
                    f"{direction}: invalid measured delay, requirement or slack on {source} -> {sink}")
        pairs = {(row[0], row[1]) for row in paths}
        missing_launch = launch.keys() - {source for source, _ in pairs}
        missing_latch = latch.keys() - {sink for _, sink in pairs}
        require(not missing_launch and not missing_latch,
                f"{direction}: unmatched endpoints: launch {sorted(missing_launch)}, capture {sorted(missing_latch)}")
        slowest = max(paths, key=lambda row: row[3])
        require(slowest[3] == worst and margin == LIMIT - worst,
                f"{direction}: native summary and routed detail disagree")
        result[direction] = {
            "logical_bit_count": width,
            "launch_endpoint_count": len(launch),
            "capture_endpoint_count": len(latch),
            "routed_pair_count": len(pairs),
            "measured_row_count": len(paths),
            "routed_pairs": sorted(pairs),
            "worst_pair": list(slowest[:2]),
            "worst_routed_delay_ns": float(worst),
            "margin_ns": float(margin),
        }
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("capture_dir", type=Path, help="fresh TimeQuest capture inside the native project")
    args = parser.parse_args()
    capture = args.capture_dir.resolve(strict=True)
    project = capture.parent
    report = {"schema": "rivet-ddr-mailbox-net-delay/v1", "status": "failed", "limit_ns": float(LIMIT),
              "corners": {}, "errors": []}
    try:
        report["fit"] = same_fit(project, capture)
        endpoints = capture / "endpoints.txt"
        report["endpoint_inventory"] = bind(endpoints)
        per_corner = inventory(endpoints, project)
        for corner in CORNERS:
            raw = capture / f"{corner}.rpt"
            try:
                record = report["corners"][corner] = {"raw_report": bind(raw)}
                directions = summarize(raw, per_corner[corner])
                record["directions"] = directions
                for direction, result in directions.items():
                    if result["margin_ns"] < 0:
                        report["errors"].append(f"{corner} {direction}: "
                                                f"{result['margin_ns']:.3f} ns margin on {result['worst_pair']}")
            except (OSError, ValueError) as error:
                report["errors"].append(f"{corner}: {error}")
    except (OSError, ValueError, KeyError) as error:
        report["errors"].append(str(error))
    if not report["errors"]:
        report["status"] = "passed"
    target = capture / "mailbox-net-delay.json"
    with target.open("x") as stream:
        json.dump(report, stream, indent=2)
        stream.write("\n")
    for error in report["errors"]:
        print(error, file=sys.stderr)
    print(f"{report['status']}: {target}")
    return int(bool(report["errors"]))


if __name__ == "__main__":
    sys.exit(main())
