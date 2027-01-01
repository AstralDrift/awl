"""Harbor adapter for awl: uploads the static binary into the task container and runs
`awl --trust --output-format json -p INSTRUCTION` there, the instruction read from a file (--trust: the task's
AGENTS.md loads, as other harnesses read it; json: a reply that is cut after its first words is asked for again,
which text output, already printed, does not allow). The result is /logs/agent/answer.json, written at the end.
awl needs no runtime, so install is one file copy.

Env (host side, read when the job starts):
  AWL_BIN      path to the awl binary (default: <repo>/zig-out/bin/awl)
  AWL_TB_URL   model endpoint as seen from the container, IPv4 literal
               (awl has no DNS), e.g. http://172.21.0.9:18080/run/awl
  AWL_TB_MODEL model id
  AWL_*        any other awl setting (e.g. AWL_THINK_MAX=4096) is passed through to the container
  AWL_SYSTEM   a prompt file on the host: it is copied into the container, and the setting names the copy
  AWL_TB_DEADLINE  on: awl gets AWL_DEADLINE = the task's agent timeout (as Harbor resolved it, multiplier
               included) minus 30 s for Harbor's own teardown; a number N: minus N s instead. Unset or off:
               no deadline (an AWL_DEADLINE of your own still passes through as above).
"""
import asyncio
import json
import os
import re
import shlex
import sys
import tempfile
from pathlib import Path, PurePosixPath

from harbor.agents.capabilities import AgentCapabilities
from harbor.agents.installed.base import BaseInstalledAgent, with_prompt_template
from harbor.environments.base import BaseEnvironment
from harbor.models.agent.context import AgentContext
from harbor.models.trajectories import Trajectory

REPO = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO / "arena"))
import atif  # noqa: E402


def agent_time_left() -> float | None:
    """Seconds left on the asyncio timeout Harbor runs this agent under (asyncio.wait_for, or Harbor's
    wait_for_real_time): the innermost Timeout whose task is this one. Harbor does not hand an agent its
    timeout, so it is read from the event loop's timers (CPython's own attributes); None if none is found."""
    try:  # CPython internals (asyncio.Timeout is 3.11+): a change there only loses the deadline, never the run
        loop, me = asyncio.get_running_loop(), asyncio.current_task()
        left = [h.when() - loop.time() for h in getattr(loop, "_scheduled", ())
                if not h.cancelled() and isinstance(t := getattr(getattr(h, "_callback", None), "__self__", None), asyncio.Timeout)
                and getattr(t, "_task", None) is me]
        return min(left, default=None)
    except Exception:
        return None


def deadline_env(setting: str | None, left: float | None, warn=lambda msg: None) -> dict:
    """AWL_DEADLINE for AWL_TB_DEADLINE (`setting`) and the time Harbor gives the agent (`left`, seconds).
    A setting it cannot use only loses the deadline, never the trial: `warn` says why."""
    setting = (setting or "").strip().lower()
    if not setting or setting == "off" or left is None:
        return {}
    try:
        margin = 30 if setting == "on" else int(setting)
    except ValueError:
        margin = -1
    if margin < 0:
        warn(f"AWL_TB_DEADLINE is on, off or a margin in whole seconds, not {setting!r}: no deadline")
        return {}
    if margin >= int(left):
        warn(f"AWL_TB_DEADLINE's margin of {margin} s is not less than the agent's {int(left)} s: no deadline")
        return {}
    return {"AWL_DEADLINE": str(int(left) - margin)}


def hosts_seen(text: str) -> dict:
    """Which of the overlay's names (gateway-net.yaml.in) an /etc/hosts maps to 127.0.0.1 and to nothing else."""
    names = re.findall(r'"([^":]+):127\.0\.0\.1"', (REPO / "arena/harbor/gateway-net.yaml.in").read_text())
    at: dict = {}
    for line in text.splitlines():
        for name in (words := line.split("#")[0].split())[1:]:
            at.setdefault(name, set()).add(words[0])
    mapped = [n for n in names if at.get(n) == {"127.0.0.1"}]
    return {"mapped": mapped, "not_mapped": [n for n in names if n not in mapped]}


class EgressCheck:
    """Writes what the task container's /etc/hosts maps, as the agent is about to start, to egress.json in the trial's
    folder: beside the agent's logs, not in them, because the container can write there. It never changes the trial:
    a check that cannot be done leaves no file, and arena/tb_report.py then says that nothing was observed."""

    async def setup(self, environment: BaseEnvironment) -> None:
        await super().setup(environment)
        try:
            got = await environment.exec("cat /etc/hosts", user="root", timeout_sec=10)
            if got.return_code:
                raise RuntimeError(got.stderr or f"exit {got.return_code}")
            (Path(self.logs_dir).parent / "egress.json").write_text(json.dumps(hosts_seen(got.stdout or "")) + "\n")
        except Exception as e:
            self.logger.warning(f"egress check: could not read or record the container's /etc/hosts: {e}")


class Awl(EgressCheck, BaseInstalledAgent):
    capabilities = AgentCapabilities(atif=True)

    @staticmethod
    def name() -> str:
        return "awl"

    def get_version_command(self) -> str | None:
        return "/installed-agent/awl --version"

    def parse_version(self, stdout: str) -> str:
        return stdout.strip().removeprefix("awl ").strip()

    @property
    def remote_session_logs_dir(self) -> PurePosixPath | None:
        return PurePosixPath("/logs/agent/state/awl/sessions")

    async def install(self, environment: BaseEnvironment) -> None:
        binary = os.environ.get("AWL_BIN") or str(REPO / "zig-out/bin/awl")
        await environment.upload_file(binary, "/installed-agent/awl")
        await self.exec_as_root(environment, "chmod 755 /installed-agent/awl")

    def convert_trajectory(self, logs_dir: Path) -> Trajectory | None:
        data = atif.convert_logs_dir(logs_dir)
        if data is None:
            return None
        return Trajectory.model_validate(data)

    def populate_context_post_run(self, context: AgentContext) -> None:
        try:
            trajectory = self.convert_trajectory(self.logs_dir)
        except Exception:
            self.logger.exception("Failed to convert the awl session to ATIF")
            return
        if trajectory is None:
            return
        path = self.logs_dir / "trajectory.json"
        try:
            path.write_text(
                json.dumps(trajectory.to_json_dict(), indent=2, ensure_ascii=False) + "\n",
                encoding="utf-8",
            )
        except OSError:
            self.logger.debug("Failed to write %s", path, exc_info=True)
        data = trajectory.to_json_dict()
        usage = atif.usage_of(data)
        context.n_input_tokens = usage["n_input_tokens"]
        context.n_cache_tokens = usage["n_cache_tokens"]
        context.n_output_tokens = usage["n_output_tokens"]
        cost = atif.proxy_cost(self.logs_dir)
        if cost is None:
            cost = usage.get("cost_usd")
        if cost is not None:
            context.cost_usd = cost

    @with_prompt_template
    async def run(self, instruction: str, environment: BaseEnvironment, context: AgentContext) -> None:
        env = {
            "AWL_URL": os.environ["AWL_TB_URL"],
            "AWL_MODEL": os.environ["AWL_TB_MODEL"],
            "AWL_KEY": "local",  # the proxy swaps in the real key
            "XDG_STATE_HOME": "/logs/agent/state",  # the session file comes back with the logs
            "AWL_MODE": "auto",  # named: some tasks start in the home folder or in /, where awl -p does not start by itself
        }
        # Any other AWL_* setting on the host (AWL_THINK_MAX, AWL_REASONING, ...) goes into the container too.
        # AWL_TB_DEADLINE: the time Harbor gives this run, less a margin for its teardown, so awl writes its final
        # report before Harbor kills it. Read now, at the start of the run, when the clock is already counting.
        setting = (os.environ.get("AWL_TB_DEADLINE") or "").strip().lower()
        left = agent_time_left() if setting and setting != "off" else None
        if setting and setting != "off" and left is None:
            self.logger.warning("AWL_TB_DEADLINE: no agent timeout found in Harbor's event loop; awl runs without a deadline")
        env.update(deadline_env(setting, left, self.logger.warning))
        env.update({k: v for k, v in os.environ.items()
                    if k.startswith("AWL_") and k not in ("AWL_BIN", "AWL_TB_URL", "AWL_TB_MODEL", "AWL_KEY", "AWL_URL", "AWL_MODEL", "AWL_TB_DEADLINE", "AWL_SANDBOX")})
        # The task container is the sandbox: it has no bwrap (tasks install packages) and is thrown away
        # after the run (docs/safety.md, "Running awl in a benchmark or CI container"). Set last: a host's
        # own AWL_SANDBOX (docker, on) cannot work in there, and awl -p would stop before its first request.
        env["AWL_SANDBOX"] = "off"
        # The instruction goes in a file: on this shell's command line, a model's `pkill -f` with a word of it would
        # end the run (awl blanks its own copy). x: $() drops newlines at the end.
        with tempfile.TemporaryDirectory() as tmp:
            file = Path(tmp) / "instruction"
            file.write_bytes(instruction.encode())
            file.chmod(0o644)  # the agent user reads it
            await environment.upload_file(file, "/installed-agent/instruction")
            if env.get("AWL_SYSTEM"):
                system = Path(tmp) / "system"
                system.write_bytes(Path(env["AWL_SYSTEM"]).read_bytes())
                system.chmod(0o644)
                await environment.upload_file(system, "/installed-agent/system")
                env["AWL_SYSTEM"] = "/installed-agent/system"
        await self.exec_as_agent(
            environment,
            command=(
                "p=$(cat /installed-agent/instruction && printf x) && "
                "/installed-agent/awl --trust --output-format json -p \"${p%x}\" "
                ">/logs/agent/answer.json 2>/logs/agent/awl.log; rc=$?; "
                "tail -c 2000 /logs/agent/awl.log; exit $rc"
            ),
            env=env,
        )


from harbor.agents.installed.mini_swe_agent import MiniSweAgent  # noqa: E402


class MiniSweAgentFixed(EgressCheck, MiniSweAgent):
    """Harbor's mini-swe-agent, plus the `mcp` package: litellm >= 1.10x imports it at
    startup but the install leaves it out (ModuleNotFoundError: No module named 'mcp')."""

    async def exec_as_agent(self, environment, command, *a, **kw):
        command = command.replace("--with litellm ", "--with litellm --with mcp ")
        return await super().exec_as_agent(environment, command, *a, **kw)


from harbor.agents.installed.hermes import Hermes  # noqa: E402


class HermesFixed(EgressCheck, Hermes):
    """Harbor's Hermes adapter, for Hermes builds without the `hermes version` command
    (2026-10: "'version' is not a `hermes` command")."""

    def get_version_command(self) -> str | None:
        return 'export PATH="$HOME/.local/bin:$PATH"; hermes --version 2>/dev/null || echo unknown'

    async def exec_as_agent(self, environment, command, *a, **kw):
        command = command.replace("&& hermes version", "&& (hermes --version || hermes --help >/dev/null)")
        return await super().exec_as_agent(environment, command, *a, **kw)


# Same model settings for every harness (2026-12-12): the window the server has (TB_AGENT_CTX), a 65536-token reply cap
# (TB_MAX_OUT; awl's own default), a reasoning model, and the chat completions API.
CTX_ENV, OUT_ENV = "TB_AGENT_CTX", "TB_MAX_OUT"


def _limits():
    return int(os.environ.get(CTX_ENV) or 131072), int(os.environ.get(OUT_ENV) or 65536)


from harbor.agents.installed.pi import Pi  # noqa: E402


class PiFixed(EgressCheck, Pi):
    """Harbor's pi, told the window and the reply cap: Harbor's models.json names only the model, so pi used its
    defaults (16384 per reply, as the proxy log showed)."""

    def _build_custom_models_json(self, access, model_id):
        cfg = super()._build_custom_models_json(access, model_id)
        if cfg:
            ctx, out = _limits()
            for p in cfg.get("providers", {}).values():
                for m in p.get("models", []):
                    m.update(contextWindow=ctx, maxTokens=out, reasoning=True)
        return cfg


from harbor.agents.installed.opencode import OpenCode  # noqa: E402


class OpenCodeLocal(EgressCheck, OpenCode):
    """Harbor's opencode on a provider of its own (local) that speaks chat completions, with the window and reply
    cap in its model entry. As provider "openai" it used the Responses API, where llama.cpp returned no reasoning
    text (none in the proxy log, none in opencode's own database), and it knew no limits for the model."""

    def _build_register_config_command(self):
        model_id = self.model_name.split("/", 1)[1]
        ctx, out = _limits()
        config = {"provider": {"local": {
            "npm": "@ai-sdk/openai-compatible", "name": "local",
            "options": {"baseURL": self.model_connection.configured_base_url, "apiKey": "local"},
            "models": {model_id: {"name": model_id, "reasoning": True, "tool_call": True,
                                  "limit": {"context": ctx, "output": out}}}}}}
        config = self._deep_merge(config, self._opencode_config)
        return f"mkdir -p ~/.config/opencode && echo {shlex.quote(json.dumps(config, indent=2))} > ~/.config/opencode/opencode.json"

    async def exec_as_agent(self, environment, command, *a, **kw):
        flag = f"--model={self.model_name} "
        if "opencode " in command and flag not in command:  # a Harbor change would otherwise silently drop the local provider
            raise RuntimeError(f"OpenCodeLocal: {flag!r} not in the opencode command")
        command = command.replace(flag, "--model=local/" + self.model_name.split("/", 1)[1] + " ")
        # opencode caps a reply at 32000 tokens whatever the model's limit says; this setting lifts that cap
        kw["env"] = dict(kw.get("env") or {}, OPENCODE_EXPERIMENTAL_OUTPUT_TOKEN_MAX=str(_limits()[1]))
        return await super().exec_as_agent(environment, command, *a, **kw)
