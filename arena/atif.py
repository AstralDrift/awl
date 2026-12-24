#!/usr/bin/env python3
"""Map one awl session file to one ATIF trajectory (ATIF-v1.7).

  python3 arena/atif.py SESSION.jsonl [-o trajectory.json]
  python3 arena/atif.py --logs-dir TRIAL/agent [-o trajectory.json]

The converter lives here, not in the awl binary: the release size budget
(tests/check.sh) has little room, Harbor conversion runs on the host after
the trial, and the session file already holds every message. Tool schemas
are not in the session; this file reads the built-in set from src/tools.zig
and adds a stub for any other name a call used (MCP).
"""
from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

SCHEMA = "ATIF-v1.7"
REPO = Path(__file__).resolve().parents[1]
THEN_RECORD = "then"


def _zig_strings(text, name):
    m = re.search(rf"const {name} =\n((?:    \\\\.*\n)+)", text)
    if not m:
        return ""
    parts = []
    for line in m.group(1).splitlines():
        s = line.strip()
        if s.startswith("\\\\"):
            parts.append(s[2:])
    return "".join(parts)


def builtin_tools(subagent=False):
    """OpenAI tool objects from src/tools.zig. Subagents get no agent tool."""
    src = (REPO / "src" / "tools.zig").read_text(encoding="utf-8")
    raw = _zig_strings(src, "schema_core") + _zig_strings(src, "schema_todo")
    if not subagent:
        raw += _zig_strings(src, "schema_agent")
    raw = raw.lstrip(",")
    if not raw:
        return []
    return json.loads("[" + raw + "]")


def _tool_stub(name):
    return {
        "type": "function",
        "function": {
            "name": name,
            "description": "Tool named in this session; its schema is not in the session file.",
            "parameters": {"type": "object"},
        },
    }


def read_lines(path):
    """JSON objects from a session file. Torn or blank lines are skipped."""
    out = []
    with open(path, encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if len(line) < 2 or line[0] != "{" or line[-1] != "}":
                continue
            try:
                out.append(json.loads(line))
            except json.JSONDecodeError:
                continue
    return out


def meta_of(lines):
    if lines and "awl" in lines[0] and "t" not in lines[0]:
        return lines[0]
    return {}


def session_id_of(path):
    name = Path(path).name
    return name[:-6] if name.endswith(".jsonl") else name


def _is_record(obj):
    return isinstance(obj, dict) and "awl" in obj and "t" in obj


def _is_meta(obj):
    return isinstance(obj, dict) and "awl" in obj and "t" not in obj and "role" not in obj


def _content(msg):
    c = msg.get("content")
    if c is None:
        return ""
    if isinstance(c, str):
        return c
    return json.dumps(c, ensure_ascii=False)


def parse_arguments(raw):
    """ATIF arguments must be an object. Invalid JSON stays in extra."""
    if raw is None or raw == "":
        return {}, None
    if isinstance(raw, dict):
        return raw, None
    if not isinstance(raw, str):
        return {}, json.dumps(raw)
    try:
        val = json.loads(raw)
    except json.JSONDecodeError:
        return {}, raw
    if isinstance(val, dict):
        return val, None
    return {}, raw


def match_results(calls, results):
    """First unused tool message after the reply (docs/embedding.md).

    Ids can repeat across turns, so matching stays inside this reply's results.
    A call with an id takes the first unused result with that id. A call with
    no id, or a result with no id, takes the next unused result in order.
    A missing result does not take a later call's named output.
    """
    unused = list(results)
    paired = []
    for call in calls:
        cid = call.get("id") or ""
        idx = None
        for i, r in enumerate(unused):
            rid = r.get("tool_call_id")
            if rid is None and isinstance(r.get("msg"), dict):
                rid = r["msg"].get("tool_call_id")
            rid = rid or ""
            if cid and rid and rid != cid:
                continue
            idx = i
            break
        if idx is None:
            paired.append((call, None))
        else:
            paired.append((call, unused.pop(idx)))
    return paired, unused


def _int(v):
    if isinstance(v, bool) or v is None:
        return None
    if isinstance(v, int):
        return v
    if isinstance(v, float) and v == int(v):
        return int(v)
    return None


def _metrics(rec):
    if not rec:
        return None
    m = {}
    inn, out, cached = _int(rec.get("in")), _int(rec.get("out")), _int(rec.get("cached"))
    if inn is not None:
        m["prompt_tokens"] = inn
    if out is not None:
        m["completion_tokens"] = out
    if cached is not None:
        m["cached_tokens"] = cached
    extra = {}
    if rec.get("reasoning_tokens") is not None:
        extra["reasoning_tokens"] = rec["reasoning_tokens"]
    if rec.get("ms") is not None:
        extra["duration_ms"] = rec["ms"]
    if rec.get("ttft_ms") is not None:
        extra["ttft_ms"] = rec["ttft_ms"]
    if rec.get("estimated"):
        extra["estimated"] = True
    if rec.get("purpose"):
        extra["purpose"] = rec["purpose"]
    if extra:
        m["extra"] = extra
    return m or None


def _calls_of(msg):
    out = []
    for c in msg.get("tool_calls") or []:
        fn = c.get("function") or {}
        out.append({
            "id": c.get("id") or "",
            "name": fn.get("name") or "",
            "arguments": fn.get("arguments") if "arguments" in fn else "",
        })
    return out


def find_children(session_path, sessions_dir=None):
    """Session files whose meta parent names this file (by path or basename)."""
    session_path = Path(session_path).resolve()
    folder = Path(sessions_dir) if sessions_dir else session_path.parent
    if not folder.is_dir():
        return []
    want = {str(session_path), session_path.name, str(session_path.name)}
    kids = []
    for p in sorted(folder.glob("*.jsonl")):
        if p.resolve() == session_path:
            continue
        try:
            lines = read_lines(p)
        except OSError:
            continue
        parent = meta_of(lines).get("parent")
        if not parent:
            continue
        if parent in want or Path(parent).name == session_path.name:
            kids.append(p)
    return kids


def convert_session(path, sessions_dir=None, embed_children=True):
    """One session file to one ATIF trajectory dict."""
    path = Path(path)
    lines = read_lines(path)
    meta = meta_of(lines)
    sid = session_id_of(path)
    subagent = bool(meta.get("parent"))

    starts, context_events, approvals, failed_requests = [], [], [], []
    retries, modes, networks, other_records = [], [], [], []
    end_rec = None
    tools_used = []
    pending = None  # prompt / request / tool record waiting for its message
    pending_approvals = []
    then_steps = []
    steps = []
    rewind_at = None  # index in lines of the rewind start record
    totals = {"in": 0, "out": 0, "cached": 0, "reasoning": 0}
    version = meta.get("awl") or ""
    commit = ""
    model = meta.get("model") or ""
    copied_from = meta.get("from")

    i = 0
    n = len(lines)
    # Skip the meta line
    if lines and _is_meta(lines[0]):
        i = 1

    def add_step(step):
        step["step_id"] = len(steps) + 1
        steps.append(step)
        return step

    while i < n:
        obj = lines[i]
        if _is_record(obj):
            kind = obj.get("awl")
            if kind == "start":
                starts.append({k: obj[k] for k in obj if k != "awl"})
                if obj.get("version"):
                    version = obj["version"]
                if obj.get("commit"):
                    commit = obj["commit"]
                if obj.get("model"):
                    model = obj["model"]
                if obj.get("how") == "rewind":
                    rewind_at = i
                pending = None
            elif kind == "prompt":
                pending = obj
            elif kind == "typed":
                pass
            elif kind == "request":
                if obj.get("error"):
                    failed_requests.append({k: obj[k] for k in obj if k != "awl"})
                    pending = None
                else:
                    pending = obj
                    for key, dest in (("in", "in"), ("out", "out"), ("cached", "cached"),
                                      ("reasoning_tokens", "reasoning")):
                        v = _int(obj.get(key))
                        if v is not None:
                            totals[dest] += v
                if obj.get("model"):
                    model = obj["model"]
            elif kind == "tool":
                if obj.get(THEN_RECORD) is not None:
                    then_steps.append({k: obj[k] for k in obj if k != "awl"})
                else:
                    pending = obj
            elif kind == "approval":
                pending_approvals.append({k: obj[k] for k in obj if k != "awl"})
                approvals.append({k: obj[k] for k in obj if k != "awl"})
            elif kind == "context":
                context_events.append({k: obj[k] for k in obj if k != "awl"})
            elif kind == "end":
                end_rec = {k: obj[k] for k in obj if k != "awl"}
            elif kind == "retry":
                retries.append({k: obj[k] for k in obj if k != "awl"})
            elif kind == "mode":
                modes.append({k: obj[k] for k in obj if k != "awl"})
            elif kind == "network":
                networks.append({k: obj[k] for k in obj if k != "awl"})
            else:
                other_records.append({k: obj[k] for k in obj})
            i += 1
            continue

        role = obj.get("role")
        if role == "user":
            rec = pending if pending and pending.get("awl") == "prompt" else None
            pending = None
            step = {"source": "user", "message": _content(obj)}
            if rec and rec.get("t"):
                step["timestamp"] = rec["t"]
            extra = {}
            if rec and rec.get("by"):
                extra["by"] = rec["by"]
            if extra:
                step["extra"] = extra
            add_step(step)
            i += 1
            continue

        if role == "assistant":
            rec = pending if pending and pending.get("awl") == "request" else None
            pending = None
            calls = _calls_of(obj)
            # Collect tool results that follow this reply, with their records.
            results = []
            j = i + 1
            tool_recs_ahead = []
            while j < n:
                nxt = lines[j]
                if _is_record(nxt):
                    kind = nxt.get("awl")
                    if kind == "tool" and nxt.get(THEN_RECORD) is None:
                        tool_recs_ahead.append(nxt)
                        j += 1
                        continue
                    if kind == "approval":
                        pending_approvals.append({k: nxt[k] for k in nxt if k != "awl"})
                        approvals.append({k: nxt[k] for k in nxt if k != "awl"})
                        j += 1
                        continue
                    if kind == "tool" and nxt.get(THEN_RECORD) is not None:
                        then_steps.append({k: nxt[k] for k in nxt if k != "awl"})
                        j += 1
                        continue
                    break
                if nxt.get("role") == "tool":
                    rec_t = tool_recs_ahead.pop(0) if tool_recs_ahead else None
                    results.append({"msg": nxt, "rec": rec_t, "approvals": list(pending_approvals)})
                    pending_approvals = []
                    j += 1
                    continue
                break

            paired, orphans = match_results(calls, results)
            tool_calls = []
            obs = []
            step_extra = {}
            missing = []
            for call, got in paired:
                args, raw = parse_arguments(call["arguments"])
                tc = {
                    "tool_call_id": call["id"] or f"missing-{len(tool_calls)+1}",
                    "function_name": call["name"],
                    "arguments": args,
                }
                tc_extra = {}
                if raw is not None:
                    tc_extra["arguments_raw"] = raw
                if call["name"] and call["name"] not in tools_used:
                    tools_used.append(call["name"])
                if got is None:
                    missing.append(tc["tool_call_id"])
                    if tc_extra:
                        tc["extra"] = tc_extra
                    tool_calls.append(tc)
                    continue
                rec_t = got.get("rec") or {}
                if rec_t:
                    for key in ("status", "exit", "job", "ms", "by", "net", "early", "then"):
                        if key in rec_t:
                            tc_extra[key] = rec_t[key]
                if got.get("approvals"):
                    tc_extra["approvals"] = got["approvals"]
                if tc_extra:
                    tc["extra"] = tc_extra
                tool_calls.append(tc)
                result = {
                    "source_call_id": tc["tool_call_id"],
                    "content": _content(got["msg"]),
                }
                if rec_t:
                    result["extra"] = {k: rec_t[k] for k in rec_t if k not in ("awl",)}
                obs.append(result)

            step = {
                "source": "agent",
                "message": _content(obj),
                "llm_call_count": 1,
            }
            if rec and rec.get("t"):
                step["timestamp"] = rec["t"]
            if rec and rec.get("model"):
                step["model_name"] = rec["model"]
            reasoning = obj.get("reasoning_content")
            if isinstance(reasoning, str) and reasoning:
                step["reasoning_content"] = reasoning
            if tool_calls:
                step["tool_calls"] = tool_calls
            if obs:
                step["observation"] = {"results": obs}
            mets = _metrics(rec)
            if mets:
                step["metrics"] = mets
            if missing:
                step_extra["missing_results"] = missing
            if orphans:
                step_extra["orphan_results"] = [
                    {"tool_call_id": o["msg"].get("tool_call_id"), "content": _content(o["msg"])}
                    for o in orphans
                ]
            if step_extra:
                step["extra"] = step_extra
            add_step(step)
            i = j
            pending = None
            continue

        # tool message with no open reply: keep it in extra via a user-like skip
        i += 1

    if not steps:
        steps = [{"step_id": 1, "source": "system", "message": "empty session"}]

    # Mark context reset / summary / elide on the next step after the record.
    # The record sits between messages; attach to the following step, else the last.
    if context_events:
        # Re-walk: find each context record's following message step by timestamp is fragile.
        # Attach the list on the root and mark the first step after each reset by scanning lines.
        marked = 0
        step_i = 0
        saw_context = []
        for obj in lines:
            if _is_record(obj) and obj.get("awl") == "context":
                saw_context.append(obj)
                marked = len(saw_context)
                continue
            if obj.get("role") in ("user", "assistant") and marked:
                if step_i < len(steps):
                    extra = dict(steps[step_i].get("extra") or {})
                    extra["context"] = {k: saw_context[-1][k] for k in saw_context[-1] if k != "awl"}
                    steps[step_i]["extra"] = extra
                marked = 0
            if obj.get("role") in ("user", "assistant"):
                step_i += 1

    # Rewind: messages copied into this file sit before the rewind start record.
    if rewind_at is not None:
        msg_seen = 0
        for idx, obj in enumerate(lines):
            if idx >= rewind_at:
                break
            if obj.get("role") in ("user", "assistant"):
                msg_seen += 1
        for s in steps[:msg_seen]:
            if s.get("source") in ("user", "agent"):
                s["is_copied_context"] = True

    tools = builtin_tools(subagent=subagent)
    known = {t["function"]["name"] for t in tools if isinstance(t, dict) and "function" in t}
    for name in tools_used:
        if name not in known:
            tools.append(_tool_stub(name))
            known.add(name)

    extra = {
        "session": str(path),
        "tool_schemas": "built-in set from src/tools.zig; the session file does not store the schemas sent",
    }
    if commit:
        extra["commit"] = commit
    if meta.get("cwd"):
        extra["cwd"] = meta["cwd"]
    if meta.get("parent"):
        extra["parent"] = meta["parent"]
    if copied_from:
        extra["from"] = copied_from
    if starts:
        extra["starts"] = starts
    if context_events:
        extra["context"] = context_events
    if approvals:
        extra["approvals"] = approvals
    if failed_requests:
        extra["failed_requests"] = failed_requests
    if then_steps:
        extra["plan_steps"] = then_steps
    if end_rec:
        extra["end"] = end_rec
    if retries:
        extra["retries"] = retries
    if modes:
        extra["modes"] = modes
    if networks:
        extra["networks"] = networks
    if other_records:
        extra["other_records"] = other_records

    traj = {
        "schema_version": SCHEMA,
        "session_id": sid,
        "trajectory_id": sid,
        "agent": {
            "name": "awl",
            "version": version or "unknown",
            "model_name": model or None,
            "tool_definitions": tools,
            "extra": {"commit": commit} if commit else None,
        },
        "steps": steps,
        "final_metrics": {
            "total_prompt_tokens": totals["in"],
            "total_completion_tokens": totals["out"],
            "total_cached_tokens": totals["cached"],
            "total_steps": len(steps),
            "extra": {"reasoning_tokens": totals["reasoning"]} if totals["reasoning"] else None,
        },
        "extra": extra,
    }
    # Drop empty optional fields Harbor's models accept as omitted.
    if traj["agent"]["model_name"] is None:
        del traj["agent"]["model_name"]
    if traj["agent"]["extra"] is None:
        del traj["agent"]["extra"]
    if traj["final_metrics"]["extra"] is None:
        del traj["final_metrics"]["extra"]

    if embed_children:
        kids = find_children(path, sessions_dir)
        if kids:
            embedded = []
            for kid in kids:
                embedded.append(convert_session(kid, sessions_dir=sessions_dir or kid.parent,
                                                embed_children=True))
            traj["subagent_trajectories"] = embedded
            _link_subagents(traj, embedded)
    return traj


def _link_subagents(traj, embedded):
    """Attach each agent call to the next unused child, in file order."""
    unused = list(embedded)
    for step in traj["steps"]:
        if step.get("source") != "agent":
            continue
        results = (step.get("observation") or {}).get("results") or []
        calls = {c["tool_call_id"]: c for c in step.get("tool_calls") or []}
        for res in results:
            call = calls.get(res.get("source_call_id"))
            if not call or call.get("function_name") != "agent":
                continue
            if not unused:
                break
            child = unused.pop(0)
            res["subagent_trajectory_ref"] = [{
                "trajectory_id": child["trajectory_id"],
                "session_id": child.get("session_id"),
            }]


def find_parent_session(logs_dir):
    """The parent session under a Harbor trial's agent logs dir."""
    logs_dir = Path(logs_dir)
    candidates = []
    for folder in (
        logs_dir / "state" / "awl" / "sessions",
        logs_dir / "awl" / "sessions",
        logs_dir / "sessions",
        logs_dir,
    ):
        if folder.is_dir():
            candidates.extend(sorted(folder.glob("*.jsonl")))
    # Unique by resolve
    seen = set()
    files = []
    for p in candidates:
        r = p.resolve()
        if r not in seen:
            seen.add(r)
            files.append(p)
    parents = []
    for p in files:
        try:
            meta = meta_of(read_lines(p))
        except OSError:
            continue
        if not meta.get("parent"):
            parents.append(p)
    if len(parents) == 1:
        return parents[0]
    if len(parents) > 1:
        # Newest name sorts last (awl session names are UTC start times).
        return sorted(parents, key=lambda p: p.name)[-1]
    return files[-1] if files else None


def convert_logs_dir(logs_dir):
    parent = find_parent_session(logs_dir)
    if parent is None:
        return None
    return convert_session(parent, sessions_dir=parent.parent)


def write_trajectory(traj, dest):
    dest = Path(dest)
    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.write_text(json.dumps(traj, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")


def usage_of(traj):
    """Token totals for Harbor's AgentContext, parent plus embedded subagents."""
    inn = out = cached = 0

    def add(t):
        nonlocal inn, out, cached
        fm = t.get("final_metrics") or {}
        inn += fm.get("total_prompt_tokens") or 0
        out += fm.get("total_completion_tokens") or 0
        cached += fm.get("total_cached_tokens") or 0
        for sub in t.get("subagent_trajectories") or []:
            add(sub)

    add(traj)
    cost = (traj.get("final_metrics") or {}).get("total_cost_usd")
    return {"n_input_tokens": inn, "n_output_tokens": out, "n_cache_tokens": cached, "cost_usd": cost}


def proxy_cost(logs_dir):
    """Sum cost from a proxy jsonl next to the trial logs, if one is there.

    Terminal-Bench writes one proxy log per run under arena/results/tb/proxy,
    not into the trial's agent dir. This only sees a log copied beside the
    trial. Session files have no cost field, so they do not add to the sum.
    """
    logs_dir = Path(logs_dir)
    folders = [logs_dir]
    if logs_dir.parent != logs_dir:
        folders.append(logs_dir.parent)
    total = 0.0
    found = False
    seen = set()
    for folder in folders:
        if not folder.is_dir():
            continue
        for p in list(folder.glob("*.jsonl")) + list(folder.glob("**/*proxy*.jsonl")):
            key = p.resolve()
            if key in seen:
                continue
            seen.add(key)
            try:
                for line in p.read_text(encoding="utf-8").splitlines():
                    if not line.strip():
                        continue
                    rec = json.loads(line)
                    if isinstance(rec, dict) and isinstance(rec.get("cost"), (int, float)):
                        total += rec["cost"]
                        found = True
            except (OSError, json.JSONDecodeError):
                continue
    return total if found else None


def main(argv=None):
    p = argparse.ArgumentParser(description="Convert an awl session file to an ATIF trajectory")
    p.add_argument("session", nargs="?", help="session .jsonl file")
    p.add_argument("--logs-dir", help="Harbor trial agent logs dir (finds the parent session)")
    p.add_argument("-o", "--output", help="write here (default: stdout)")
    args = p.parse_args(argv)
    if args.logs_dir:
        traj = convert_logs_dir(args.logs_dir)
        if traj is None:
            print("atif: no session file under", args.logs_dir, file=sys.stderr)
            return 2
    elif args.session:
        traj = convert_session(args.session)
    else:
        p.print_help()
        return 2
    text = json.dumps(traj, indent=2, ensure_ascii=False) + "\n"
    if args.output:
        Path(args.output).write_text(text, encoding="utf-8")
    else:
        sys.stdout.write(text)
    return 0


if __name__ == "__main__":
    sys.exit(main())
