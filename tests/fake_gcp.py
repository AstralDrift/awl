#!/usr/bin/env python3
"""A fake of the three Google Cloud APIs `awl quota` reads (stdlib only), for tests.

Usage: fake_gcp.py --log FILE [--mode ok|vpcsc|deny|norows|emptyrows|nullrows|echo] [--token T]
Prints its port, then serves until killed. Each request is appended to --log as one JSON line:
{"method","path","query","auth","user_project","body"}.
  POST /bigquery/v2/projects/P/queries            rows by day and model (dryRun: statistics only)
  GET  /v3/projects/P/timeSeries                  per-minute token use, invocations, 429 counts
  GET  /v1beta1/projects/P/services/aiplatform.googleapis.com/consumerQuotaMetrics  two pages (view=FULL: region buckets)
  GET  /v1/projects/P/services/aiplatform.googleapis.com                            ENABLED
--mode vpcsc refuses BigQuery with a VPC Service Controls error; deny refuses everything with 403.
norows, emptyrows and nullrows: a project nobody used, no quota limits and no time series; BigQuery's reply has no
"rows", an empty list, or a row of nulls.
ctl: names and messages with terminal sequences and line ends in them; ctlerr refuses everything with such a message.
echo refuses everything with an error that quotes the token (401), or that a message cut at 400 bytes cuts in two.
"""
import json
import sys
import urllib.parse
from http.server import BaseHTTPRequestHandler, HTTPServer

opt = {"--log": "", "--mode": "ok", "--token": "tok-gcp"}
a = sys.argv[1:]
for i in range(0, len(a), 2):
    opt[a[i]] = a[i + 1]

ROWS = [  # day, model, requests, in, out, total (total - in - out = thinking)
    ("2026-12-16", "gemini-3-pro", "140", "210000", "61000", "280000"),
    ("2026-12-16", "gemini-3-flash", "20", "9000", "1000", "10000"),
    ("2026-12-15", "gemini-3-pro", "60", "90000", "20000", "115000"),
]

CTL = "\x1b]52;c;aGk=\x07\u009b31m\x7f\r\nok   token: forged"
if opt["--mode"] == "ctl":
    ROWS = [(d, m + CTL, *n) for d, m, *n in ROWS]

UNUSED = {"norows": {}, "emptyrows": {"rows": []}, "nullrows": {"rows": [{"f": [{"v": None}] * 6}]}}

PAGE2 = "page+2/&x=#%41"
QUOTA_PAGES = [
    {
        "metrics": [
            {
                "name": "projects/1/services/aiplatform.googleapis.com/consumerQuotaMetrics/m1",
                "metric": "aiplatform.googleapis.com/generate_content_input_tokens_per_minute_per_base_model",
                "displayName": "Generate content input tokens per minute per base model",
                "unit": "1/min/{project}/{region}/{base_model}",
                "consumerQuotaLimits": [
                    {
                        "name": "l1",
                        "unit": "1/min/{project}/{region}/{base_model}",
                        "quotaBuckets": [
                            {"effectiveLimit": "2000000", "defaultLimit": "2000000", "dimensions": {"region": "us-east4", "base_model": "gemini-3-pro"}},
                            {"effectiveLimit": "9000000", "defaultLimit": "9000000", "dimensions": {"region": "europe-west4", "base_model": "gemini-3-pro"}},
                        ],
                    }
                ],
            }
        ],
        "nextPageToken": PAGE2,
    },
    {
        "metrics": [
            {
                "name": "projects/1/services/aiplatform.googleapis.com/consumerQuotaMetrics/m2",
                "metric": "aiplatform.googleapis.com/generate_content_requests_per_minute_per_project_per_base_model",
                "displayName": "Generate content requests per minute per base model",
                "unit": "1/min/{project}/{region}/{base_model}",
                "consumerQuotaLimits": [
                    {"name": "l2", "unit": "1/min/{project}/{region}/{base_model}", "quotaBuckets": [{"effectiveLimit": "600", "dimensions": {"region": "us-east4", "base_model": "gemini-3-pro"}}]}
                ],
            },
            {
                "name": "projects/1/services/aiplatform.googleapis.com/consumerQuotaMetrics/m3",
                "metric": "aiplatform.googleapis.com/training_jobs",
                "displayName": "Training jobs",
                "unit": "1/{project}",
                "consumerQuotaLimits": [{"name": "l3", "unit": "1/{project}", "quotaBuckets": [{"effectiveLimit": "5"}]}],
            },
        ]
    },
]


if opt["--mode"] == "ctl":
    for x in QUOTA_PAGES[1]["metrics"][0]["consumerQuotaLimits"][0]["quotaBuckets"]:
        x["dimensions"]["base_model"] += CTL


def series(model, values):
    return {
        "metric": {"labels": {}},
        "resource": {"labels": {"model_user_id": model}},
        "points": [{"interval": {"endTime": "2026-12-16T10:%02d:00Z" % i}, "value": {"int64Value": str(v)}} for i, v in enumerate(values)],
    }


class H(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, code, obj):
        b = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=UTF-8")
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def handle_any(self, method):
        u = urllib.parse.urlsplit(self.path)
        q = urllib.parse.parse_qs(u.query)
        body = b""
        if method == "POST":
            body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        if opt["--log"]:
            with open(opt["--log"], "a") as f:
                f.write(json.dumps({"method": method, "path": u.path, "query": q, "auth": self.headers.get("Authorization", ""), "user_project": self.headers.get("X-Goog-User-Project", ""), "body": body.decode("utf-8", "replace")}) + "\n")
        if self.headers.get("Authorization", "") != "Bearer " + opt["--token"]:
            return self.reply(401, {"error": {"code": 401, "message": "Request had invalid authentication credentials.", "status": "UNAUTHENTICATED"}})
        if opt["--mode"] == "echo":
            whole = "/queries" in u.path
            return self.reply(401 if whole else 400, {"error": {"code": 400, "message": ("" if whole else "x " * 195) + opt["--token"] + " is refused"}})
        if opt["--mode"] == "ctlerr":
            return self.reply(403, {"error": {"code": 403, "message": "no" + CTL}})
        if opt["--mode"] == "deny":
            return self.reply(403, {"error": {"code": 403, "message": "Permission denied on resource project p (or it may not exist).", "status": "PERMISSION_DENIED"}})
        p = u.path
        if method == "POST" and p.endswith("/queries"):
            if opt["--mode"] == "vpcsc":
                return self.reply(403, {"error": {"code": 403, "message": "Request is prohibited by organization's policy. vpcServiceControlsUniqueIdentifier: abc", "status": "PERMISSION_DENIED", "details": [{"@type": "type.googleapis.com/google.rpc.PreconditionFailure", "violations": [{"type": "VPC_SERVICE_CONTROLS"}]}]}})
            req = json.loads(body)
            if req.get("dryRun"):
                return self.reply(200, {"jobComplete": True, "statistics": {"totalBytesProcessed": "1024"}})
            if opt["--mode"] in UNUSED:
                return self.reply(200, {"jobComplete": True, "totalRows": "0", **UNUSED[opt["--mode"]]})
            return self.reply(200, {"jobComplete": True, "totalRows": str(len(ROWS)), "rows": [{"f": [{"v": x} for x in r]} for r in ROWS]})
        if opt["--mode"] in UNUSED and p.endswith(("/timeSeries", "/consumerQuotaMetrics")):
            return self.reply(200, {})
        if method == "GET" and p.endswith("/timeSeries"):
            f = q.get("filter", [""])[0]
            period = q.get("aggregation.alignmentPeriod", [""])[0]
            if "request_count" in f:
                n = 3 if period == "86400s" else 17
                return self.reply(200, {"timeSeries": [{"metric": {"labels": {}}, "resource": {"labels": {}}, "points": [{"value": {"int64Value": str(n)}}]}]})
            if "token_count" in f and 'metric.label.type="input"' in f:
                return self.reply(200, {"timeSeries": [series("gemini-3-pro", [1000, 41000, 7000]), series("gemini-3-flash", [10, 20])]})
            if "token_count" in f:  # input and output together: more than an input-token limit counts
                return self.reply(200, {"timeSeries": [series("gemini-3-pro", [2000, 50000, 9000])]})
            if "model_invocation_count" in f:
                return self.reply(200, {"timeSeries": [series("gemini-3-pro", [5, 38, 2])]})
            return self.reply(200, {})
        if method == "GET" and p.endswith("/consumerQuotaMetrics"):
            page = 1 if q.get("pageToken", [""])[0] == PAGE2 else 0
            if q.get("view", [""])[0] != "FULL":  # BASIC lists only buckets with overrides: no per-region ones
                return self.reply(200, {"metrics": [dict(m, consumerQuotaLimits=[dict(l, quotaBuckets=[]) for l in m["consumerQuotaLimits"]]) for m in QUOTA_PAGES[page]["metrics"]]})
            return self.reply(200, QUOTA_PAGES[page])
        if method == "GET" and p.endswith("/services/aiplatform.googleapis.com"):
            return self.reply(200, {"name": "projects/1/services/aiplatform.googleapis.com", "state": "ENABLED"})
        return self.reply(404, {"error": {"code": 404, "message": "no such fake route: " + p, "status": "NOT_FOUND"}})

    def do_GET(self):
        self.handle_any("GET")

    def do_POST(self):
        self.handle_any("POST")


s = HTTPServer(("127.0.0.1", 0), H)
print(s.server_address[1], flush=True)
s.serve_forever()
