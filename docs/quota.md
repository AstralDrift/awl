# quota: what your accounts have used, and how much is left

`/quota` (and `awl quota` in a script) shows, in one place, what the model accounts you work through
have used and how close they are to their limits. It reads the account owner's own usage APIs with
your own login. awl never borrows another tool's sign-in. Nothing is fetched until you ask:
startup, memory and the requests awl sends are unchanged when no account is set up.

The first source is **Google Cloud**: a project's Vertex AI traffic, which is also where a Gemini
Enterprise seat's agy traffic is logged when your organization routes it to a project. More sources
(an OpenRouter key's credit, a gateway's budget) fit the same panel later.

## Set up

Write `~/.config/awl/accounts.json` (`$XDG_CONFIG_HOME/awl/accounts.json`; `AWL_ACCOUNTS=FILE`
reads another file, `AWL_ACCOUNTS=off` reads none). Only `project` is needed:

```json
{
  "gcp": {
    "project": "my-project",
    "region": "us-east4",
    "usage_table": "my_dataset.vertex_usage",
    "token_cmd": "gcloud auth print-access-token"
  }
}
```

| Key | Default | Meaning |
|---|---|---|
| `project` | (needed) | the Google Cloud project whose usage and quotas are read |
| `region` | `us-east4` | the region quota limits are shown for (`global` for global limits) |
| `location` | `global` | the Vertex AI location `AWL_URL=gcp` sends requests to |
| `usage_table` | none | `DATASET.TABLE` of a BigQuery view of the project's Vertex AI request-response logs, for your own tokens by day and by model. Without it the panel shows only the project's quotas and throttling |
| `user` | you | whose tokens the BigQuery view is read for (an email); empty: the identity of the token |
| `token_cmd` | `gcloud auth print-access-token` | a command that prints an OAuth access token for your Google account. It runs as you, outside the sandbox, and is run again after 30 minutes |
| `endpoint` | Google's hosts | one base URL for BigQuery, Cloud Monitoring, Service Usage and `AWL_URL=gcp`'s Vertex AI (a proxy, a private endpoint, a test server) |

Your Google account needs read access in the project: BigQuery Data Viewer and Job User on the view's
dataset, Monitoring Viewer, and Service Usage Consumer. awl sends the project as the quota project
(`X-Goog-User-Project`), so the calls count against that project, not gcloud's own.

The account file holds no secret: the token comes from `token_cmd` each time. The project name is
yours: it stays in your config folder, which the model's commands cannot read or write.

## What it shows

    › /quota 7d
    Google Cloud: my-project, us-east4, last 7d
    your tokens: 1.2M in, 340k out, 55k thinking; 812 requests
      day          requests       in      out    total
      2026-12-16        140     210k      61k     280k
      …
      model              requests       in      out  thinking    total
      gemini-3-pro            402     800k     200k       40k     1.0M
    project quota: peak 1-minute use in the last 24h against the limit in us-east4
      input tokens per minute   gemini-3-pro    41.0k of 2.00M    2%
      requests per minute       gemini-3-pro        38 of 600    6%
    throttled (HTTP 429): 3 in 24h, 17 in 7d

- **your tokens** come from the BigQuery view (`usage_table`): requests, input, output and thinking
  tokens (the total less input and output) by day and by model, for the window (`24h`, `7d`, `30d`).
  The view is the project's Vertex AI request-response log export, with `timestamp`, `labels.user_id`
  (`user:EMAIL` or `EMAIL`), `labels.model` and
  `jsonpayload_v1_inferenceresponselog.metadata.{prompttokencount,candidatestokencount,totaltokencount}`.
  A table name ending in `*` is a wildcard table, read only as far back as the window.
- **project quota** comes from Service Usage (the project's per-minute generate-content limits for
  `aiplatform.googleapis.com` in `region`, the smallest where several apply) and Cloud Monitoring (the
  busiest minute of the last 24 hours, by model: `publisher/online_serving/token_count`, counted as the
  limit counts, input or output, and `model_invocation_count`). A limit's `base_model` is matched to
  the metric's `model_user_id`; a model whose names differ shows a peak of 0. The quota is the
  project's: everyone on it shares it.
- **throttled** counts the project's HTTP 429 answers from Vertex AI (Cloud Monitoring).

Each part fails on its own: a part that cannot be read says why and the rest still shows.
`/quota doctor` checks each step and says what to fix:

1. the account file: found, and `project` set
2. the token: `token_cmd` printed one
3. BigQuery: the view can be queried (a dry run, which costs nothing)
4. Cloud Monitoring: the project's metrics can be read
5. Service Usage: Vertex AI is enabled in the project and its quotas can be read
6. agy, if installed: signed in (`agy login --status`)

A refusal from VPC Service Controls is named as one: the fix is your organization's perimeter
(access level or ingress rule), not your IAM role.

## In a script

    awl quota [doctor] [--window 24h|7d|30d] [--user EMAIL] [--json]

Run it in a folder that does not hold the accounts file: in your home folder, `~/.config/awl/accounts.json` counts
as part of the project, where commands could write, and is not read ([safety.md](safety.md)).

`--json` prints one JSON object (`{"gcp":{"project":…,"window":…,"tokens":{…},"days":[…],
"models":[…],"quotas":[…],"throttled":{…},"errors":[…]}}`). Exit status: 0, or 1 when a part could
not be read, 2 for bad arguments or no account.

## With the model

When an account is set up, the model gets a read-only `quota` tool that returns the same panel
as text, so it can check how much is left before handing a big job to agy, pick a faster model when
the project is being throttled, or answer "how much have I used this week?". It runs without asking:
it only reads, and changes nothing. Its result, which names the project and its usage, goes to the
model's server like any tool result: leave the account out (`AWL_ACCOUNTS=off`) when that server should
not see it. `AWL_NETWORK=off` turns the tool off.

When agy stops with a quota error, its result to the model carries the project's throttle count
and the busiest quota, so the model can say how close to the limit you are instead of only "check
`agy usage`". `/agy` shows the same lines under agy's own `agy usage`.

## Vertex AI as awl's own model server

`AWL_URL=gcp` sends awl's own requests to Vertex AI in the account file's project and `location`
(`https://HOST/v1/projects/PROJECT/locations/LOCATION/endpoints/openapi`; HOST is `aiplatform.googleapis.com`
for `global`, `aiplatform.LOCATION.rep.googleapis.com` for `us` and `eu`, and
`LOCATION-aiplatform.googleapis.com` for any other), with a token from `token_cmd` unless `AWL_KEY` or `AWL_KEY_CMD` is set. Model ids are Vertex's, such as
`google/gemini-3-pro`.

This is per-token Vertex AI usage, billed to the project. It is not a Gemini Enterprise seat: the
seat's credits cover Antigravity, and Antigravity's terms do not let other software use its sign-in.
To work on the seat, hand work to agy (the agy tool, [agy.md](agy.md)), and watch both with `/quota`.

## What is not verified

The Google API shapes here follow Google's public REST documentation. The e2e test runs them against
a fake server (`endpoint`). Two things only a live project shows: that its limits' `base_model` names
match Monitoring's `model_user_id`, and that the BigQuery view has the columns above. `/quota doctor`,
then `/quota`, on your project settles both.
