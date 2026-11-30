#!/usr/bin/env python3
"""Estimate API cost per bake-off lane from one or more Workflow transcript directories."""

import argparse
import glob
import json
import os
import re
import sys
from collections import defaultdict
from datetime import datetime

FIELDS = ("input", "cache_write", "cache_read", "output")
LANE_LABEL = re.compile(r"^(build|reverify|diagnose):L(\d+):([^:]+)")
OLD_LANE_LABEL = re.compile(r"^(build|reverify|diagnose):([^:]+)")


def load_labels(directory):
    labels = {}
    journal = os.path.join(directory, "journal.jsonl")
    if os.path.exists(journal):
        with open(journal) as handle:
            for line in handle:
                try:
                    record = json.loads(line)
                except json.JSONDecodeError:
                    continue
                if record.get("type") == "started" and record.get("agentId"):
                    labels[record["agentId"]] = record.get("label") or ""
    for meta in glob.glob(os.path.join(directory, "agent-*.meta.json")):
        agent = os.path.basename(meta)[len("agent-"):-len(".meta.json")]
        if agent not in labels:
            with open(meta) as handle:
                labels[agent] = json.load(handle).get("description") or ""
    return labels


def price_request(prices, model, usage):
    entry = prices.get(model)
    if not entry or entry.get("unknown"):
        return None
    prompt = usage["input"] + usage["cache_write_5m"] + usage["cache_write_1h"] + usage["cache_read"]
    tier = entry
    long_context = entry.get("long_context")
    if long_context and prompt > long_context["threshold_tokens"]:
        tier = long_context
    return (
        usage["input"] * tier["input"]
        + usage["cache_write_5m"] * tier["cache_write_5m"]
        + usage["cache_write_1h"] * tier["cache_write_1h"]
        + usage["cache_read"] * tier["cache_read"]
        + usage["output"] * tier["output"]
    ) / 1_000_000


def read_agent(path, prices):
    seen = set()
    tokens = dict.fromkeys(FIELDS, 0)
    cost = 0.0
    unpriced = set()
    per_model = {}
    with open(path) as handle:
        for line in handle:
            try:
                record = json.loads(line)
            except json.JSONDecodeError:
                continue
            message = record.get("message")
            if record.get("type") != "assistant" or not isinstance(message, dict):
                continue
            raw = message.get("usage")
            key = message.get("id") or record.get("uuid")
            if not raw or key in seen:
                continue
            seen.add(key)
            write = raw.get("cache_creation_input_tokens") or 0
            split = raw.get("cache_creation") or {}
            write_1h = split.get("ephemeral_1h_input_tokens") or 0
            usage = {
                "input": raw.get("input_tokens") or 0,
                "cache_write_5m": write - write_1h,
                "cache_write_1h": write_1h,
                "cache_read": raw.get("cache_read_input_tokens") or 0,
                "output": raw.get("output_tokens") or 0,
            }
            model = message.get("model") or "unknown"
            priced = price_request(prices, model, usage)
            bucket = per_model.setdefault(model, new_bucket())
            for target in (tokens, bucket["tokens"]):
                target["input"] += usage["input"]
                target["cache_write"] += write
                target["cache_read"] += usage["cache_read"]
                target["output"] += usage["output"]
            bucket["messages"] += 1
            if priced is None:
                unpriced.add(model)
                bucket["unpriced"].add(model)
            else:
                cost += priced
                bucket["cost"] += priced
    return tokens, cost, unpriced, len(seen), per_model


def agent_span(path):
    first = last = None
    with open(path) as handle:
        for line in handle:
            try:
                stamp = json.loads(line).get("timestamp")
                moment = datetime.fromisoformat(stamp.replace("Z", "+00:00")).timestamp() if stamp else None
            except (json.JSONDecodeError, ValueError, AttributeError):
                continue
            if moment is None:
                continue
            first = moment if first is None else min(first, moment)
            last = moment if last is None else max(last, moment)
    return first, last


def kind_of(label):
    match = LANE_LABEL.match(label or "") or OLD_LANE_LABEL.match(label or "")
    return match.group(1) if match else None


def group_of(label):
    match = LANE_LABEL.match(label or "")
    if match:
        kind, lane, builder = match.groups()
        return f"L{lane}", builder, "builder" if kind == "build" else "overhead"
    match = OLD_LANE_LABEL.match(label or "")
    if match:
        kind, builder = match.groups()
        return builder, builder, "builder" if kind == "build" else "overhead"
    return None, None, "overhead"


def new_bucket():
    return {"tokens": dict.fromkeys(FIELDS, 0), "cost": 0.0, "unpriced": set(), "messages": 0, "agents": 0}


def add(bucket, tokens, cost, unpriced, messages):
    for field in FIELDS:
        bucket["tokens"][field] += tokens[field]
    bucket["cost"] += cost
    bucket["unpriced"] |= unpriced
    bucket["messages"] += messages
    bucket["agents"] += 1


def cost_value(bucket):
    return None if bucket["unpriced"] else round(bucket["cost"], 4)


def canonical(directories):
    unique = []
    for directory in directories:
        path = os.path.realpath(directory)
        if path not in unique:
            unique.append(path)
    return unique


def summarize(directories, prices):
    if isinstance(directories, str):
        directories = [directories]
    directories = canonical(directories)
    lanes = defaultdict(lambda: {"builder": new_bucket(), "overhead": new_bucket(), "builders": set(), "sources": set(), "build_seconds": 0.0, "race_start": None, "race_end": None})
    shared = new_bucket()
    models = defaultdict(new_bucket)
    items = []
    for directory in directories:
        directory_labels = load_labels(directory)
        for path in sorted(glob.glob(os.path.join(directory, "agent-*.jsonl"))):
            items.append((directory, directory_labels, path))
    for directory, labels, path in items:
        agent = os.path.basename(path)[len("agent-"):-len(".jsonl")]
        tokens, cost, unpriced, messages, per_model = read_agent(path, prices)
        lane, builder, role = group_of(labels.get(agent, ""))
        if lane:
            parts = lanes[lane]
            parts["builders"].add(builder)
            parts["sources"].add(os.path.basename(directory.rstrip("/")))
            kind = kind_of(labels.get(agent, ""))
            start, end = agent_span(path)
            if start is not None and kind in ("build", "reverify"):
                if kind == "build":
                    parts["build_seconds"] += end - start
                parts["race_start"] = start if parts["race_start"] is None else min(parts["race_start"], start)
                parts["race_end"] = end if parts["race_end"] is None else max(parts["race_end"], end)
        target = lanes[lane][role] if lane else shared
        add(target, tokens, cost, unpriced, messages)
        for model, bucket in per_model.items():
            add(models[model], bucket["tokens"], bucket["cost"], bucket["unpriced"], bucket["messages"])
    rows = []
    for lane, parts in sorted(lanes.items(), key=lambda item: (not re.fullmatch(r"L\d+", item[0]), int(item[0][1:]) if re.fullmatch(r"L\d+", item[0]) else 0, item[0])):
        builder, overhead = parts["builder"], parts["overhead"]
        total = None
        if cost_value(builder) is not None and cost_value(overhead) is not None:
            total = round(builder["cost"] + overhead["cost"], 4)
        rows.append({
            "lane": lane,
            "builder": ", ".join(sorted(parts["builders"])),
            "sources": sorted(parts["sources"]),
            "builder_tokens": builder["tokens"],
            "builder_cost": cost_value(builder),
            "builder_unpriced_models": sorted(builder["unpriced"]),
            "overhead_tokens": overhead["tokens"],
            "overhead_cost": cost_value(overhead),
            "overhead_unpriced_models": sorted(overhead["unpriced"]),
            "total_cost": total,
            "build_seconds": round(parts["build_seconds"]),
            "race_seconds": round(parts["race_end"] - parts["race_start"]) if parts["race_start"] is not None else None,
            "assistant_messages": builder["messages"] + overhead["messages"],
        })
    everything = new_bucket()
    for bucket in [shared] + [part for parts in lanes.values() for part in (parts["builder"], parts["overhead"])]:
        for field in FIELDS:
            everything["tokens"][field] += bucket["tokens"][field]
        everything["cost"] += bucket["cost"]
        everything["unpriced"] |= bucket["unpriced"]
        everything["messages"] += bucket["messages"]
    return {
        "directories": list(directories),
        "lanes": rows,
        "shared_overhead": {"tokens": shared["tokens"], "cost": cost_value(shared), "unpriced_models": sorted(shared["unpriced"]), "agents": shared["agents"]},
        "by_model": {model: {"tokens": b["tokens"], "cost": cost_value(b), "assistant_messages": b["messages"]} for model, b in sorted(models.items())},
        "total": {"tokens": everything["tokens"], "cost": cost_value(everything), "priced_cost": round(everything["cost"], 4), "unpriced_models": sorted(everything["unpriced"]), "assistant_messages": everything["messages"]},
    }


def money(value):
    return "n/a" if value is None else f"${value:,.4f}"


def count(value):
    return f"{value:,}"


def duration(seconds):
    if seconds is None:
        return "n/a"
    minutes, rest = divmod(int(seconds), 60)
    return f"{minutes}:{rest:02d}"


def render(summary):
    late = {name for row in summary["lanes"] for name in row["sources"]}
    multi = len(late) > 1
    lines = [f"{'lane / builder':<26} {'input':>10} {'cache wr':>12} {'cache rd':>13} {'output':>10} {'builder':>10} {'verify/diag':>12} {'total':>10} {'build':>8} {'race':>8}"]
    for row in summary["lanes"]:
        tokens = row["builder_tokens"]
        lines.append(
            f"{(row['lane'] if row['lane'] == row['builder'] else row['lane'] + ' ' + row['builder'])[:26]:<26} {count(tokens['input']):>10} {count(tokens['cache_write']):>12} {count(tokens['cache_read']):>13} "
            f"{count(tokens['output']):>10} {money(row['builder_cost']):>10} {money(row['overhead_cost']):>12} {money(row['total_cost']):>10}"
            f" {duration(row['build_seconds']):>8} {duration(row['race_seconds']):>8}"
            + (f"  [{', '.join(row['sources'])}]" if multi else "")
        )
    shared = summary["shared_overhead"]
    tokens = shared["tokens"]
    lines.append(
        f"{'setup/score/other':<26} {count(tokens['input']):>10} {count(tokens['cache_write']):>12} {count(tokens['cache_read']):>13} "
        f"{count(tokens['output']):>10} {'':>10} {money(shared['cost']):>12} {money(shared['cost']):>10}"
    )
    total = summary["total"]
    tokens = total["tokens"]
    lines.append(
        f"{'all':<26} {count(tokens['input']):>10} {count(tokens['cache_write']):>12} {count(tokens['cache_read']):>13} "
        f"{count(tokens['output']):>10} {'':>10} {'':>12} {money(total['cost']):>10}"
    )
    lines.append("")
    lines.append("Token columns are the lane's builder agents; verify/diag is that lane's reverify and diagnose agents.")
    lines.append("build and race are agent time (m:ss), not launch to PASS: build is the summed wall time of the lane's builder agents; race is first builder agent start to last re-verify agent end.")
    if total["unpriced_models"]:
        lines.append(f"No price for {', '.join(total['unpriced_models'])}; affected costs are n/a (priced part: {money(total['priced_cost'])}).")
    lines.append("By model:")
    for model, bucket in summary["by_model"].items():
        t = bucket["tokens"]
        lines.append(
            f"  {model:<20} msgs {bucket['assistant_messages']:>5}  in {count(t['input'])}  cw {count(t['cache_write'])}  "
            f"cr {count(t['cache_read'])}  out {count(t['output'])}  {money(bucket['cost'])}"
        )
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directories", nargs="+", help="Workflow transcript directories (agent-*.jsonl, *.meta.json, journal.jsonl); several are merged by lane, with the source directory shown when more than one contributes")
    parser.add_argument("--prices", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), "prices.json"))
    parser.add_argument("--json", action="store_true", help="print JSON instead of a table")
    args = parser.parse_args()
    for directory in canonical(args.directories):
        if not glob.glob(os.path.join(directory, "agent-*.jsonl")):
            sys.exit(f"no agent-*.jsonl transcripts in {directory}")
    with open(args.prices) as handle:
        prices = json.load(handle)["models"]
    summary = summarize(args.directories, prices)
    print(json.dumps(summary, indent=2) if args.json else render(summary))


if __name__ == "__main__":
    main()
