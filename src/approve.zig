const std = @import("std");
const linux = std.os.linux;
const sandbox = @import("sandbox.zig");
const sys = @import("sys.zig");

pub const Decision = struct { run: bool, why: []const u8 = "" };

pub const Here = struct {
    public: *const fn ([]const u8) bool,
    program: *const fn ([]const u8) ?[]const u8,
    settings_open: *const fn () bool,
    network: bool = false,
    needs_none: bool = false,
};

pub const Kind = enum { command, network, always_network, url };

pub fn decide(kind: Kind, text: []const u8, given: Here) Decision {
    var here = given;
    here.network = kind == .network or kind == .always_network;
    var why: ?[]const u8 = if (kind == .url) leads(webHost(text), here) else line(text, here);
    if (why == null and here.network and here.settings_open()) why = open_settings;
    if (why != null and std.mem.eql(u8, why.?, git_starts)) {
        here.network = false;
        here.needs_none = true;
        if (line(text, here) == null) why = if (kind == .network) git_starts ++ "; it runs unasked without network: true" else git_starts ++ "; it runs unasked while the network is off";
    }
    return if (why) |w| .{ .run = false, .why = w } else .{ .run = true };
}

const git_starts = "git with the network can start programs that a repository names";
const gh_starts = "gh can start git, and " ++ git_starts;
const other_program = "another program may stand behind this name here";
const no_program = "awl finds no program of this name on PATH";
const open_settings = "programs may read settings here that commands can write";
const pushes = "it changes another repository";
const no_url = "not a public web address";
const no_public = "its address is not known to be a public one";
const project_code = "it can run the project's own code with the network";
const no_read = "shell syntax awl does not follow";
const no_option = "an option awl does not know";
const no_command = "not on awl's list of safe commands";
const discards = "it can discard work";
const overwrites = "it can delete or overwrite files";
const starts = "it runs other commands";
const publishes = "it publishes, which cannot be taken back";
const writes_api = "it can write to an API";
const other_host = "a host other than github.com";

const Word = struct { text: []const u8, glob: bool = false };

fn line(cmd: []const u8, here: Here) ?[]const u8 {
    const S = struct {
        var text: [16 << 10]u8 = undefined;
        var words: [256]Word = undefined;
    };
    if (cmd.len > S.text.len) return "too long to check";
    for (cmd) |c| if ((c < 0x20 and c != '\t' and c != '\n') or c == 0x7f) return no_read;
    var n: usize = 0;
    var from: usize = 0;
    var nw: usize = 0;
    var in_word = false;
    var glob = false;
    var brace = false;
    var brace_expands = false;
    var needs_command = true;
    var unquoted = true;
    var checked_one = false;
    var i: usize = 0;
    while (true) {
        const c: u8 = if (i < cmd.len) cmd[i] else '\n';
        switch (c) {
            ' ', '\t', '\n', ';', '|', '&', '>' => {
                var fd = false;
                if (in_word) {
                    if (brace and brace_expands) return no_read;
                    const t = S.text[from..n];
                    fd = c == '>' and unquoted and t.len > 0 and std.mem.indexOfNone(u8, t, "0123456789") == null;
                    if (c == '>' and brace) return no_read;
                    if (!fd) {
                        if (nw == S.words.len) return "too long to check";
                        S.words[nw] = .{ .text = t, .glob = glob };
                        nw += 1;
                    }
                    in_word = false;
                }
                const next: u8 = if (i + 1 < cmd.len) cmd[i + 1] else 0;
                if (c == ' ' or c == '\t') {
                    i += 1;
                    continue;
                }
                if (c == '>' or (c == '&' and next == '>')) {
                    i = redirect(cmd, i) orelse return "it writes to a file with >";
                    continue;
                }
                if (c == '&' and next != '&') return "it goes to the background with &";
                const joins = c == '&' or c == '|';
                if (nw == 0) {
                    if (joins or c == ';' or (needs_command and checked_one and i >= cmd.len)) return no_read;
                } else {
                    const name = S.words[0].text;
                    if (simple(S.words[0..nw], here)) |why| return why;
                    if (here.network) if (if (std.mem.eql(u8, name, "gh")) gh_starts else here.program(name)) |why| return why;
                    checked_one = true;
                    nw = 0;
                    needs_command = joins;
                }
                if (i >= cmd.len) return if (checked_one) null else no_read;
                i += if (joins and next == c) 2 else 1;
                continue;
            },
            '(', ')', '<', '`', '$' => return if (c == '$' or c == '`') "a $ or ` stands for something awl cannot see" else no_read,
            '#' => if (!in_word) {
                while (i < cmd.len and cmd[i] != '\n') i += 1;
                continue;
            },
            else => {},
        }
        if (c == '\\' and i + 1 < cmd.len and cmd[i + 1] == '\n') {
            i += 2;
            continue;
        }
        if (!in_word) {
            in_word = true;
            from = n;
            glob = false;
            brace = false;
            brace_expands = false;
            unquoted = true;
        }
        switch (c) {
            '\'' => {
                unquoted = false;
                const end = std.mem.indexOfScalarPos(u8, cmd, i + 1, '\'') orelse return no_read;
                @memcpy(S.text[n..][0 .. end - i - 1], cmd[i + 1 .. end]);
                n += end - i - 1;
                i = end + 1;
                continue;
            },
            '"' => {
                unquoted = false;
                i += 1;
                while (true) : (i += 1) {
                    if (i >= cmd.len) return no_read;
                    var q = cmd[i];
                    if (q == '"') break;
                    const next: u8 = if (i + 1 < cmd.len) cmd[i + 1] else 0;
                    if (q == '`' or (q == '$' and next != '"' and next != ' ')) return "a $ or ` stands for something awl cannot see";
                    if (q == '\\') switch (next) {
                        '\n' => {
                            i += 1;
                            continue;
                        },
                        '$', '`', '"', '\\' => {
                            i += 1;
                            q = next;
                        },
                        else => {},
                    };
                    S.text[n] = q;
                    n += 1;
                }
                i += 1;
                continue;
            },
            '\\' => {
                if (i + 1 >= cmd.len) return no_read;
                unquoted = false;
                i += 1;
                S.text[n] = cmd[i];
            },
            else => {
                if (c == '*' or c == '?' or c == '[') glob = true;
                if (c == '{') brace = true;
                if (brace and (c == ',' or (c == '.' and n > from and S.text[n - 1] == '.'))) brace_expands = true;
                S.text[n] = c;
            },
        }
        n += 1;
        i += 1;
    }
}

fn redirect(cmd: []const u8, at: usize) ?usize {
    const both = cmd[at] == '&';
    var i = at + 1 + @as(usize, @intFromBool(both));
    if (!both and i < cmd.len and cmd[i] == '&') {
        i += 1;
        if (i >= cmd.len or (cmd[i] != '1' and cmd[i] != '2')) return null;
        i += 1;
    } else {
        if (i < cmd.len and cmd[i] == '>') i += 1;
        while (i < cmd.len and (cmd[i] == ' ' or cmd[i] == '\t')) i += 1;
        if (!std.mem.startsWith(u8, cmd[i..], "/dev/null")) return null;
        i += "/dev/null".len;
    }
    return if (i >= cmd.len or std.mem.indexOfScalar(u8, " \t\n;|&", cmd[i]) != null) i else null;
}

const Args = enum { none, one, files, names, script, scripts, urls, clone, remote, gh_repo, gh_api, new_branch };

const reads_with_any_option = "cat head tail wc ls cut tr nl tac comm paste pwd stat du df basename dirname realpath readlink cmp md5sum sha1sum sha256sum grep echo true false sleep uname whoami nproc which";

const Spec = struct { name: []const u8, args: Args, opts: []const u8 = "", one_dash_long: bool = false, letters_go_on: bool = false, project_code: bool = false };

const git_look = "-- -NUM -n: -p -u --patch --no-patch -s --stat? --shortstat --numstat --name-only --name-status --oneline --graph --all --branches? --tags? --remotes? --decorate? --no-decorate --abbrev-commit --abbrev? --format? --pretty? --date? --since? --until? --after? --before? --author? --committer? --grep? -i --invert-grep --merges --no-merges --first-parent --reverse --max-count? --skip? --follow --topo-order --date-order -S: -G: -L: --pickaxe-regex --color? --no-color --word-diff? -w --ignore-all-space -b --ignore-space-change --ignore-blank-lines -M? -C? --find-renames? --no-renames --diff-filter? --cached --staged --merge-base --quiet --exit-code --check --summary --minimal --patience --histogram -U: --unified? --no-ext-diff --no-textconv --left-right --cherry-pick --full-history --raw -z --text -a --relative? --source --compact-summary --dirstat?";
const gh_out = " --json: -q: --jq: -t: --template: -R: --repo:";
const gh_list = "-L: --limit: -s: --state: -A: --author: -a: --assignee: -l: --label: -S: --search:" ++ gh_out;
const gh_search = "-L: --limit: --json: -q: --jq: -t: --template: -R: --repo: --owner: --language: --state: --label: --author: --assignee: --sort: --order: --filename: --extension: --match: --created: --updated: --visibility:";
const npm_add = "-D --save-dev -S --save -E --save-exact -P --save-prod -O --save-optional --no-save --no-audit --no-fund --legacy-peer-deps --prefer-offline --prefer-dedupe --ignore-scripts --silent -s --no-progress --package-lock-only -q --quiet --verbose --include? --omit?";
const pnpm_add = "-D --save-dev -P --save-prod -O --save-optional -E --save-exact --frozen-lockfile --no-frozen-lockfile --prefer-offline --offline --ignore-scripts --silent -r --recursive -w --workspace-root";
const yarn_add = "-D --dev -E --exact -P --peer -O --optional --frozen-lockfile --immutable --silent --ignore-scripts --non-interactive";
const bun_add = "-d -D --dev -E --exact --frozen-lockfile --production --no-save --silent";
const pip_add = "-r: --requirement: -c: --constraint: -e: --editable: -U --upgrade -q --quiet -v --verbose --user --no-cache-dir --no-deps --pre --disable-pip-version-check --no-input --break-system-packages --prefer-binary --no-build-isolation --dry-run";
const cargo_run = "-r --release --all --workspace --all-targets --all-features --no-default-features --features: -F: -p: --package: --bin: --bins --lib --tests --test: --example: --examples --bench: --benches --locked --offline --frozen --target: -j: --jobs: -q --quiet -v --verbose --no-run --no-fail-fast --message-format: --profile: --doc --no-deps --keep-going";

const specs = [_]Spec{
    .{ .name = "diff", .args = .files, .opts = "-u -r -q -N -w -b -B -i -y -U: --brief --unified? --recursive --color?" },
    .{ .name = "date", .args = .none, .opts = "-u --utc -d: --date: -I? --iso-8601? -R" },
    .{ .name = "sort", .args = .files, .opts = "-n -r -u -k: -t: -h -V -f -b -g -s -z --reverse --unique --numeric-sort" },
    .{ .name = "uniq", .args = .one, .opts = "-c -d -u -i --count" },
    .{ .name = "file", .args = .files, .opts = "-b --brief -i --mime -L" },
    .{ .name = "tree", .letters_go_on = true, .args = .files, .opts = "-L: -a -d -f -I: -P: --dirsfirst --noreport" },
    .{ .name = "jq", .args = .files, .opts = "-r -c -n -s -e -S -M -C -a -j -R -f: --raw-output --compact-output --null-input --slurp --exit-status --sort-keys --raw-input --tab --indent:" },
    .{ .name = "rg", .args = .files, .opts = "-- -NUM -i -n -N -l -c -v -w -x -F -o -S -s -U -u -P -q -e: -t: -T: -g: -A: -B: -C: -m: -M: -j: --files --hidden --no-ignore --glob: --iglob: --type: --type-not: --ignore-case --line-number --no-line-number --files-with-matches --files-without-match --count --count-matches --fixed-strings --only-matching --multiline --max-count: --max-depth: --context: --after-context: --before-context: --heading --no-heading --json --stats --color: --sort: --no-messages --follow --word-regexp" },
    .{ .name = "find", .args = .files, .one_dash_long = true, .opts = "-name: -iname: -path: -ipath: -wholename: -regex: -iregex: -type: -maxdepth: -mindepth: -size: -mtime: -mmin: -newer: -empty -print -print0 -ls -not -o -a -or -and -prune -L -H" },
    .{ .name = "mkdir", .args = .files, .opts = "-p -v --parents" },
    .{ .name = "touch", .args = .files },

    .{ .name = "git status", .args = .files, .opts = "-- -s --short -b --branch --porcelain? --long -u? --untracked-files? --ignored? -v --verbose -z --show-stash --ahead-behind --no-renames" },
    .{ .name = "git log", .args = .files, .opts = git_look },
    .{ .name = "git show", .args = .files, .opts = git_look },
    .{ .name = "git diff", .args = .files, .opts = git_look },
    .{ .name = "git shortlog", .args = .files, .opts = "-s -n -e --summary --numbered --email --all --no-merges --since? --until? --group?" },
    .{ .name = "git blame", .args = .files, .opts = "-- -L: -w -M? -C? -l -s -e -p --porcelain --date?" },
    .{ .name = "git grep", .args = .files, .opts = "-- -n -i -l -w -E -F -P -h -H -I -q -c -p -e: -A: -B: -C: --cached --untracked --count --name-only --files-with-matches --line-number --ignore-case --heading --break" },
    .{ .name = "git ls-files", .args = .files, .opts = "-- -c -d -m -o -i -s -z -t -v -x: --cached --deleted --modified --others --ignored --stage --exclude-standard --exclude? --full-name --error-unmatch" },
    .{ .name = "git ls-tree", .args = .files, .opts = "-r -d -t -l -z --name-only --name-status --full-tree --full-name" },
    .{ .name = "git rev-parse", .args = .files, .opts = "--short? --abbrev-ref? --verify -q --quiet --show-toplevel --git-dir --git-common-dir --show-prefix --show-cdup --is-inside-work-tree --symbolic-full-name" },
    .{ .name = "git rev-list", .args = .files, .opts = "-n: --count --left-right --all --max-count? --merges --no-merges --first-parent --since? --until?" },
    .{ .name = "git merge-base", .args = .files, .opts = "-a --all --is-ancestor --fork-point" },
    .{ .name = "git describe", .args = .files, .opts = "--tags --always --dirty? --abbrev? --long --all --exact-match" },
    .{ .name = "git cat-file", .args = .files, .opts = "-p -t -s -e" },
    .{ .name = "git check-ignore", .args = .files, .opts = "-- -v -q" },
    .{ .name = "git show-ref", .args = .files, .opts = "--heads --tags -s -q --verify --quiet" },
    .{ .name = "git reflog", .args = .none, .opts = "-NUM -n:" },
    .{ .name = "git branch", .args = .none, .opts = "-a --all -r --remotes -v --verbose --list --show-current --contains? --no-contains? --merged? --no-merged? --sort? --format? --points-at? --color? --no-color" },
    .{ .name = "git tag", .args = .none, .opts = "-l --list -n? --sort? --contains? --merged? --points-at? --format?" },
    .{ .name = "git remote", .args = .none, .opts = "-v --verbose" },
    .{ .name = "git remote show", .args = .remote, .opts = "-n" },
    .{ .name = "git remote get-url", .args = .remote, .opts = "--all --push" },
    .{ .name = "git stash list", .args = .none },
    .{ .name = "git stash show", .args = .one, .opts = "-p --patch --stat --name-only --name-status" },
    .{ .name = "git worktree list", .args = .none, .opts = "--porcelain -v" },
    .{ .name = "git submodule status", .args = .none, .opts = "--recursive" },
    .{ .name = "git add", .args = .files, .opts = "-- -A --all -u --update -N --intent-to-add -v --verbose -n --dry-run" },
    .{ .name = "git commit", .args = .files, .opts = "-- -m: --message: -F: --file: -a --all -q --quiet -s --signoff -v --verbose --allow-empty" },
    .{ .name = "git switch", .args = .one, .opts = "-c: --create: -q --quiet -d --detach --guess --no-guess -t --track?" },
    .{ .name = "git checkout", .args = .new_branch, .opts = "-b: -q --quiet" },
    .{ .name = "git clone", .args = .clone, .opts = "-q --quiet -v --verbose --progress --depth: -b: --branch: --single-branch --no-single-branch --no-tags --recurse-submodules? --recursive --shallow-submodules --bare -n --no-checkout -j: --jobs: --filter: --sparse -o: --origin:" },
    .{ .name = "git fetch", .args = .remote, .opts = "-q --quiet -v --verbose -a --append --all -t --tags -n --no-tags --unshallow --progress --no-progress --dry-run -j: --jobs: -4 -6 --recurse-submodules? --no-recurse-submodules" },
    .{ .name = "git pull", .args = .remote, .opts = "-q --quiet -v --verbose --ff-only --ff --no-ff --rebase -r --no-rebase --autostash --no-autostash --no-edit --tags --unshallow --stat --progress --no-progress" },
    .{ .name = "git ls-remote", .args = .remote, .opts = "-q --quiet -h --heads --branches -t --tags --refs --get-url --symref --exit-code" },

    .{ .name = "gh auth status", .args = .none, .opts = "-a --active" },
    .{ .name = "gh pr view", .args = .one, .opts = "-c --comments" ++ gh_out },
    .{ .name = "gh pr list", .args = .none, .opts = "-B: --base: -H: --head: -d --draft " ++ gh_list },
    .{ .name = "gh pr status", .args = .none, .opts = "-c --conflict-status" ++ gh_out },
    .{ .name = "gh pr diff", .args = .one, .opts = "--name-only --patch --color: -R: --repo:" },
    .{ .name = "gh pr checks", .args = .one, .opts = "--watch --required --fail-fast -i: --interval:" ++ gh_out },
    .{ .name = "gh issue view", .args = .one, .opts = "-c --comments" ++ gh_out },
    .{ .name = "gh issue list", .args = .none, .opts = "-m: --milestone: --mention: " ++ gh_list },
    .{ .name = "gh issue status", .args = .none, .opts = gh_out },
    .{ .name = "gh repo view", .args = .one, .opts = "-b: --branch: --json: -q: --jq: -t: --template:" },
    .{ .name = "gh repo list", .args = .one, .opts = "-L: --limit: --json: -q: --jq: -t: --template: -l: --language: --source --fork --archived --no-archived --topic: --visibility:" },
    .{ .name = "gh repo clone", .args = .gh_repo },
    .{ .name = "gh run list", .args = .none, .opts = "-L: --limit: -b: --branch: -w: --workflow: -s: --status: -e: --event: -u: --user: -c: --commit: --created: -a --all" ++ gh_out },
    .{ .name = "gh run view", .args = .one, .opts = "--log --log-failed -v --verbose --exit-status -j: --job: -a: --attempt:" ++ gh_out },
    .{ .name = "gh run watch", .args = .one, .opts = "--exit-status --compact -i: --interval: -R: --repo:" },
    .{ .name = "gh workflow list", .args = .none, .opts = "-a --all -L: --limit:" ++ gh_out },
    .{ .name = "gh workflow view", .args = .one, .opts = "-y --yaml -r: --ref: -R: --repo:" },
    .{ .name = "gh release list", .args = .none, .opts = "-L: --limit: --exclude-drafts --exclude-pre-releases -O: --order:" ++ gh_out },
    .{ .name = "gh release view", .args = .one, .opts = gh_out },
    .{ .name = "gh label list", .args = .none, .opts = "-L: --limit: -S: --search: --order: --sort:" ++ gh_out },
    .{ .name = "gh search code", .args = .files, .opts = gh_search },
    .{ .name = "gh search commits", .args = .files, .opts = gh_search },
    .{ .name = "gh search issues", .args = .files, .opts = gh_search },
    .{ .name = "gh search prs", .args = .files, .opts = gh_search },
    .{ .name = "gh search repos", .args = .files, .opts = gh_search },
    .{ .name = "gh api", .args = .gh_api, .opts = "-X: --method: -H: --header: -f: --raw-field: -F: --field: --paginate --slurp -q: --jq: -t: --template: --cache: -i --include --silent" },

    .{ .name = "curl", .args = .urls, .opts = "-s --silent -S --show-error -f --fail --fail-with-body -I --head -i --include -v --verbose -N --no-buffer -4 -g --globoff --compressed -m: --max-time: --connect-timeout: --retry: --retry-delay: --retry-max-time: --retry-all-errors --retry-connrefused --max-redirs: -A: --user-agent: -H: --header: -X: --request: -o: --output: -w: --write-out: -r: --range: --no-progress-meter --http1.1 --http2" },

    .{ .name = "npm install", .project_code = true, .args = .names, .opts = npm_add },
    .{ .name = "npm i", .project_code = true, .args = .names, .opts = npm_add },
    .{ .name = "npm add", .project_code = true, .args = .names, .opts = npm_add },
    .{ .name = "npm ci", .project_code = true, .args = .none, .opts = npm_add },
    .{ .name = "npm view", .project_code = true, .args = .names, .opts = "--json" },
    .{ .name = "npm ls", .project_code = true, .args = .names, .opts = "-a --all --depth? --json --long -g --global" },
    .{ .name = "npm outdated", .project_code = true, .args = .names, .opts = "--json" },
    .{ .name = "npm audit", .project_code = true, .args = .none, .opts = "--json --omit?" },
    .{ .name = "npm test", .project_code = true, .args = .none, .opts = "-s --silent" },
    .{ .name = "npm run", .project_code = true, .args = .script, .opts = "-s --silent" },
    .{ .name = "pnpm install", .project_code = true, .args = .none, .opts = pnpm_add },
    .{ .name = "pnpm i", .project_code = true, .args = .none, .opts = pnpm_add },
    .{ .name = "pnpm add", .project_code = true, .args = .names, .opts = pnpm_add },
    .{ .name = "pnpm test", .project_code = true, .args = .none },
    .{ .name = "pnpm run", .project_code = true, .args = .script },
    .{ .name = "yarn", .project_code = true, .args = .none, .opts = yarn_add },
    .{ .name = "yarn install", .project_code = true, .args = .none, .opts = yarn_add },
    .{ .name = "yarn add", .project_code = true, .args = .names, .opts = yarn_add },
    .{ .name = "yarn test", .project_code = true, .args = .none },
    .{ .name = "yarn run", .project_code = true, .args = .script },
    .{ .name = "bun install", .project_code = true, .args = .names, .opts = bun_add },
    .{ .name = "bun add", .project_code = true, .args = .names, .opts = bun_add },
    .{ .name = "bun test", .project_code = true, .args = .names },
    .{ .name = "bun run", .project_code = true, .args = .script },
    .{ .name = "pip install", .project_code = true, .args = .names, .opts = pip_add },
    .{ .name = "pip list", .args = .none, .opts = "--outdated --format:" },
    .{ .name = "pip show", .args = .names, .opts = "-f --files" },
    .{ .name = "pip freeze", .args = .none },
    .{ .name = "uv sync", .project_code = true, .args = .none, .opts = "--frozen --locked --all-extras --extra: --group: --all-groups --dev --no-dev -q --quiet -U --upgrade --no-install-project --all-packages --inexact" },
    .{ .name = "uv add", .project_code = true, .args = .names, .opts = "--dev --group: --optional: --extra: -r: --requirements: --editable -q --quiet --frozen --no-sync" },
    .{ .name = "uv lock", .project_code = true, .args = .none, .opts = "--check --locked -U --upgrade -q --quiet" },
    .{ .name = "uv tree", .project_code = true, .args = .none },
    .{ .name = "uv pip install", .project_code = true, .args = .names, .opts = "-r: --requirement: -e: --editable: -U --upgrade -q --quiet --system --no-deps" },
    .{ .name = "uv pip list", .project_code = true, .args = .none },
    .{ .name = "poetry install", .project_code = true, .args = .none, .opts = "--no-root -n --no-interaction --with: --without: --only: --all-extras -E: --extras: -q" },
    .{ .name = "pytest", .project_code = true, .args = .files, .opts = "-q -v -x -s -l -k: -m: -n: -r: --tb? --lf --ff --maxfail? --durations? --collect-only --co --no-header" },
    .{ .name = "cargo fetch", .project_code = true, .args = .none, .opts = "--locked --target: -q -v" },
    .{ .name = "cargo build", .project_code = true, .args = .none, .opts = cargo_run },
    .{ .name = "cargo check", .project_code = true, .args = .none, .opts = cargo_run },
    .{ .name = "cargo clippy", .project_code = true, .args = .none, .opts = cargo_run },
    .{ .name = "cargo doc", .project_code = true, .args = .none, .opts = cargo_run },
    .{ .name = "cargo test", .project_code = true, .args = .names, .opts = cargo_run },
    .{ .name = "cargo add", .project_code = true, .args = .names, .opts = "--dev --build --features: -F: --optional --no-default-features -p: --package: --rename: -q --dry-run" },
    .{ .name = "cargo update", .project_code = true, .args = .none, .opts = "-p: --package: -w --workspace -q --dry-run" },
    .{ .name = "cargo install", .project_code = true, .args = .names, .opts = "--locked --version: --features: --bin: -q" },
    .{ .name = "cargo tree", .project_code = true, .args = .none, .opts = "-p: --package: -i: --invert: -e: --edges: -d --duplicates --depth:" },
    .{ .name = "cargo metadata", .project_code = true, .args = .none, .opts = "--no-deps --format-version:" },
    .{ .name = "cargo search", .project_code = true, .args = .names, .opts = "--limit:" },
    .{ .name = "go mod download", .project_code = true, .args = .names, .one_dash_long = true, .opts = "-x -json" },
    .{ .name = "go mod tidy", .project_code = true, .args = .none, .one_dash_long = true, .opts = "-v -x" },
    .{ .name = "go get", .project_code = true, .args = .names, .one_dash_long = true, .opts = "-u -t -v -x" },
    .{ .name = "go install", .project_code = true, .args = .names, .one_dash_long = true, .opts = "-v -x" },
    .{ .name = "go build", .project_code = true, .args = .names, .one_dash_long = true, .opts = "-v -x -race -tags: -mod: -p:" },
    .{ .name = "go vet", .project_code = true, .args = .names, .one_dash_long = true, .opts = "-v -tags: -json" },
    .{ .name = "go test", .project_code = true, .args = .names, .one_dash_long = true, .opts = "-v -race -short -cover -failfast -json -run: -skip: -count: -timeout: -bench: -tags: -p: -parallel:" },
    .{ .name = "go list", .project_code = true, .args = .names, .one_dash_long = true, .opts = "-m -u -json -deps -e -f: -versions" },
    .{ .name = "go version", .project_code = true, .args = .none },
    .{ .name = "zig build", .project_code = true, .args = .scripts, .one_dash_long = true, .opts = "-Doptimize? -Dtest-filter? --summary:" },
    .{ .name = "zig fetch", .args = .urls, .opts = "" },
    .{ .name = "zig version", .args = .none },
    .{ .name = "make", .project_code = true, .args = .scripts, .opts = "-j? -k -s -n -C: --silent --keep-going --dry-run" },
    .{ .name = "bundle install", .project_code = true, .args = .none, .opts = "--jobs: --retry: --quiet" },
    .{ .name = "gem install", .project_code = true, .args = .names, .opts = "-v: --version: --no-document -N --user-install" },
    .{ .name = "composer install", .project_code = true, .args = .none, .opts = "--no-dev -n --no-interaction --prefer-dist --no-progress -o --optimize-autoloader --no-scripts -q" },
    .{ .name = "mix deps.get", .project_code = true, .args = .none },
    .{ .name = "dotnet restore", .project_code = true, .args = .none },
    .{ .name = "dotnet build", .project_code = true, .args = .none },
    .{ .name = "dotnet test", .project_code = true, .args = .none },
    .{ .name = "mise install", .project_code = true, .args = .names },
};

const script_names = "all build test tests check lint typecheck type-check types format-check fmt-check deps";
const versioned = "git gh node npm pnpm yarn bun python python3 pip uv cargo rustc go zig make cmake gcc clang curl wget jq rg ruby gem java docker";

const known = [_][2][]const u8{
    .{ "git push", pushes },
    .{ "git reset,git clean,git checkout,git restore,git switch,git stash,git rm,git rebase,git reflog,git gc,git prune,git filter-branch,git update-ref,git commit,git worktree,git submodule", discards },
    .{ "git branch,git tag,git remote", "it changes branches, tags or remotes" },
    .{ "git config", "it sets git's config" },
    .{ "npm publish,npm unpublish,npm deprecate,npm dist-tag,pnpm publish,yarn publish,yarn npm,bun publish,cargo publish,cargo yank,gem push,gem yank,uv publish,poetry publish,twine,docker push,podman push,mvn deploy,dotnet nuget", publishes },
    .{ "gh repo delete,gh release delete,gh issue delete,gh cache delete,gh run delete,gh label delete,gh gist delete", "it deletes or replaces something on GitHub" },
    .{ "gh", "it may change something on GitHub" },
    .{ "rm,rmdir,mv,cp,dd,shred,truncate,tee,install,ln,rsync,sed,sort,uniq,tree,find,unlink,chmod,chown", overwrites },
    .{ "sh,bash,zsh,dash,fish,eval,exec,source,.,xargs,env,sudo,doas,su,time,timeout,nohup,setsid,nice,command,builtin,python,python3,node,deno,ruby,perl,php,awk,npx,bunx,uvx,pnpm,npm,yarn,bun,uv,make,go,cargo,zig,ssh,parallel,watch", starts },
};

fn has(list: []const u8, x: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, list, ' ');
    while (it.next()) |y| if (std.mem.eql(u8, x, y)) return true;
    return false;
}

fn begins(w: []const Word, name: []const u8) usize {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, name, ' ');
    while (it.next()) |x| : (n += 1) if (n == w.len or !std.mem.eql(u8, w[n].text, x)) return 0;
    return n;
}

fn unknown(w: []const Word) []const u8 {
    const c = w[0].text;
    if (std.mem.indexOfScalar(u8, c, '=')) |k| if (k > 0 and std.mem.indexOfScalar(u8, c[0..k], '/') == null) return "it sets a variable for the command";
    for (known) |k| {
        var it = std.mem.splitScalar(u8, k[0], ',');
        while (it.next()) |name| if (begins(w, name) > 0) return k[1];
    }
    if (std.mem.indexOfScalar(u8, c, '/') != null) return "it runs a program by its path";
    return no_command;
}

fn simple(words: []Word, here: Here) ?[]const u8 {
    var w = words;
    const eq = std.mem.eql;
    const c = w[0].text;
    if (w[0].glob) return no_read;
    if (here.network and eq(u8, c, "git")) return git_starts;
    if (eq(u8, c, "cd")) return if (w.len != 2 or w[1].glob or w[1].text.len == 0 or w[1].text[0] == '-') no_read else null;
    if (has(reads_with_any_option, c)) return null;
    if (eq(u8, c, "sed")) return printedLines(w);
    if (w.len == 2 and eq(u8, w[1].text, "--version") and has(versioned, c)) return if (here.network and has("yarn pnpm cargo rustc go", c)) project_code else null;
    if (eq(u8, c, "git")) while (w.len > 1 and w[1].text.len > 0 and w[1].text[0] == '-') {
        const o = w[1].text;
        const n: usize = if (eq(u8, o, "--no-pager") or eq(u8, o, "-P")) 1 else if (eq(u8, o, "-C") and w.len > 2) 2 else return if (std.mem.startsWith(u8, o, "-c") or std.mem.startsWith(u8, o, "--config-env")) "it sets git's config for the command" else no_option;
        if (n == 2 and w[2].glob) return no_read;
        w = w[n..];
        w[0] = .{ .text = "git" };
    };
    if (w.len > 2 and (eq(u8, c, "python") or eq(u8, c, "python3")) and eq(u8, w[1].text, "-m") and eq(u8, w[2].text, "pip")) {
        if (here.network) return project_code;
        w = w[2..];
    }
    if (eq(u8, w[0].text, "pip3")) w[0].text = "pip";
    var spec: ?*const Spec = null;
    var n: usize = 0;
    for (&specs) |*s| {
        const k = begins(w, s.name);
        if (k > n) {
            n = k;
            spec = s;
        }
    }
    const s = spec orelse return unknown(w);
    if (here.needs_none and usesNetwork(s)) return git_starts;
    return arguments(s, w[n..], w, here);
}

fn usesNetwork(s: *const Spec) bool {
    if (std.mem.startsWith(u8, s.name, "git ")) return (s.args == .clone or s.args == .remote) and !std.mem.eql(u8, s.name, "git remote get-url");
    return !has("diff date sort uniq file tree jq rg find mkdir touch", s.name);
}

fn printedLines(w: []const Word) ?[]const u8 {
    if (w.len < 3 or !std.mem.eql(u8, w[1].text, "-n")) return overwrites;
    const s = w[2].text;
    if (s.len < 2 or s[s.len - 1] != 'p' or std.mem.indexOfNone(u8, s, "0123456789,$p;") != null) return overwrites;
    for (w[3..]) |x| if (x.text.len > 0 and (x.text[0] == '-' or (x.glob and std.mem.indexOfScalar(u8, "*?[", x.text[0]) != null))) return no_option;
    return null;
}

const Opt = enum { flag, value, joined };

fn option(s: *const Spec, name: []const u8) ?Opt {
    var it = std.mem.tokenizeScalar(u8, s.opts, ' ');
    while (it.next()) |o| {
        if (std.mem.eql(u8, o, name)) return .flag;
        if (o.len == name.len + 1 and std.mem.startsWith(u8, o, name)) switch (o[o.len - 1]) {
            ':' => return .value,
            '?' => return .joined,
            else => {},
        };
    }
    return null;
}

fn arguments(s: *const Spec, rest: []const Word, all: []const Word, here: Here) ?[]const u8 {
    const S = struct {
        var plain: [256][]const u8 = undefined;
    };
    if (s.project_code and here.network) return project_code;
    var np: usize = 0;
    var seen: Seen = .{};
    var ended = false;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const t = rest[i].text;
        if (rest[i].glob and !(s.args == .urls and webHost(t) != null) and (s.args != .files or t[0] == '-' or std.mem.indexOfScalar(u8, "*?[", t[0]) != null)) return "a file name pattern";
        if (ended or t.len < 2 or t[0] != '-') {
            S.plain[np] = t;
            np += 1;
            continue;
        }
        if (std.mem.eql(u8, t, "--")) {
            if (option(s, t) == null) return no_option;
            ended = true;
            continue;
        }
        const no = switch (s.args) {
            .urls => curlOption(t),
            else => no_option,
        };
        if (std.mem.indexOfNone(u8, t[1..], "0123456789") == null and option(s, "-NUM") != null) continue;
        const eq_at = std.mem.indexOfScalar(u8, t, '=');
        var name = t[0 .. eq_at orelse t.len];
        var value: ?[]const u8 = if (eq_at) |k| t[k + 1 ..] else null;
        var kind = option(s, name);
        var letter: [2]u8 = .{ '-', 0 };
        if (t[1] == '-' or s.one_dash_long) {
            if (kind == null or (kind.? == .flag and value != null)) return no;
        } else if (option(s, t) != .flag) {
            for (t[1..], 2..) |c, after| {
                letter[1] = c;
                name = &letter;
                value = null;
                kind = option(s, name) orelse return no;
                if (kind.? == .flag) continue;
                if (after < t.len) {
                    if (s.letters_go_on) return no;
                    value = t[after..];
                }
                break;
            }
        }
        if (kind.? == .value and value == null) {
            i += 1;
            if (i == rest.len or rest[i].glob or (rest[i].text.len > 1 and rest[i].text[0] == '-')) return no_option;
            value = rest[i].text;
        }
        if (std.mem.startsWith(u8, s.name, "gh ") and (std.mem.eql(u8, name, "-R") or std.mem.eql(u8, name, "--repo")) and !onGitHub(value orelse "")) return other_host;
        if (seen.take(s.args, name, value orelse "")) |why| return why;
    }
    return plainWords(s, S.plain[0..np], seen, all, here);
}

const Seen = struct {
    get: bool = false,
    fields: bool = false,
    branch: bool = false,

    fn take(seen: *Seen, args: Args, name: []const u8, v: []const u8) ?[]const u8 {
        const eq = std.mem.eql;
        switch (args) {
            .urls => if (std.mem.indexOfScalar(u8, v, '\n') != null) return no_option,
            .gh_api => {},
            .new_branch => {
                if (eq(u8, name, "-b")) seen.branch = true;
                return null;
            },
            else => return null,
        }
        if (eq(u8, name, "-X") or eq(u8, name, "--request") or eq(u8, name, "--method")) {
            if (!eq(u8, v, "GET") and !eq(u8, v, "HEAD")) return writes_api;
            seen.get = true;
        } else if (eq(u8, name, "-H") or eq(u8, name, "--header")) {
            const colon = std.mem.indexOfScalar(u8, v, ':') orelse return "a header awl does not know";
            for ([_][]const u8{ "accept", "accept-language", "user-agent", "x-github-api-version", "cache-control", "range" }) |h| {
                if (std.ascii.eqlIgnoreCase(h, v[0..colon])) break;
            } else return "a header awl does not know";
            if (std.mem.indexOfScalar(u8, v, '\n') != null) return "a header awl does not know";
        } else if (eq(u8, name, "-o") or eq(u8, name, "--output")) {
            if (!eq(u8, v, "-") and !eq(u8, v, "/dev/null")) return "it writes to a file";
        } else if (eq(u8, name, "-w") or eq(u8, name, "--write-out")) {
            if (std.mem.indexOf(u8, v, "%output") != null or (v.len > 0 and v[0] == '@')) return "it writes to a file";
        } else if (args == .gh_api and (eq(u8, name, "-f") or eq(u8, name, "--raw-field") or eq(u8, name, "-F") or eq(u8, name, "--field"))) {
            if ((name[1] == 'F' or eq(u8, name, "--field")) and std.mem.indexOf(u8, v, "=@") != null) return "it sends a file";
            seen.fields = true;
        }
        return null;
    }
};

fn onGitHub(x: []const u8) bool {
    if (std.mem.startsWith(u8, x, "https://github.com/")) return true;
    return std.mem.indexOfScalar(u8, x, ':') == null and std.mem.count(u8, x, "/") < 2;
}

fn curlOption(t: []const u8) []const u8 {
    if (std.mem.eql(u8, t, "--location") or (t[1] != '-' and std.mem.indexOfScalar(u8, t, 'L') != null)) return "it follows redirects to any address";
    for ([_][]const u8{ "-d", "-F", "-T", "--data", "--json", "--form", "--upload" }) |x| if (std.mem.startsWith(u8, t, x)) return writes_api;
    return no_option;
}

fn plainWords(s: *const Spec, p: []const []const u8, seen: Seen, all: []const Word, here: Here) ?[]const u8 {
    if (std.mem.startsWith(u8, s.name, "gh ") and s.args == .one) for (p) |x| {
        const place = std.mem.startsWith(u8, s.name, "gh repo ") or std.mem.indexOf(u8, x, "://") != null;
        if (place and !onGitHub(x)) return other_host;
    };
    switch (s.args) {
        .files, .names => {},
        .none => if (p.len > 0) return unknown(all),
        .one => if (p.len > 1) return unknown(all),
        .script, .scripts => {
            if (s.args == .script and p.len != 1) return no_command;
            for (p) |x| if (!has(script_names, x)) return "a script or target awl does not know";
        },
        .urls => {
            if (p.len == 0) return no_url;
            for (p) |x| if (leads(webHost(x), here)) |why| return why;
        },
        .clone => {
            if (p.len == 0 or p.len > 2) return no_url;
            if (leads(repoHost(p[0]), here)) |why| return why;
        },
        .gh_repo => if (p.len == 0 or p.len > 2 or !onGitHub(p[0])) return other_host,
        .remote => if (p.len > 0) {
            if (!remoteName(p[0])) {
                const host = repoHost(p[0]) orelse return "not a remote or a web address";
                if (leads(host, here)) |why| return why;
            }
            for (p[1..]) |r| if (r.len == 0 or r[0] == '+' or std.mem.indexOfScalar(u8, r, ':') != null) return "it can overwrite a branch";
        },
        .new_branch => if (!seen.branch or p.len > 1) return discards,
        .gh_api => {
            if (p.len != 1 or std.mem.indexOf(u8, p[0], "://") != null) return no_url;
            if (seen.fields and !seen.get) return writes_api;
        },
    }
    return null;
}

fn remoteName(x: []const u8) bool {
    if (x.len == 0 or x[0] == '.' or x[0] == '-') return false;
    for (x) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.')) return false;
    return true;
}

fn leads(host: ?[]const u8, here: Here) ?[]const u8 {
    const h = host orelse return no_url;
    return if (here.network and !here.public(h)) no_public else null;
}

fn webHost(u: []const u8) ?[]const u8 {
    for ([_][]const u8{ "https://", "http://" }) |s| if (std.mem.startsWith(u8, u, s)) return hostOf(u[s.len..]);
    return null;
}

fn hostOf(r: []const u8) ?[]const u8 {
    for (r) |c| if (c <= ' ' or c == 0x7f or c == '\\') return null;
    const auth = r[0 .. std.mem.indexOfScalar(u8, r, '/') orelse r.len];
    const colon = std.mem.indexOfScalar(u8, auth, ':') orelse auth.len;
    if (colon < auth.len) for (auth[colon + 1 ..]) |c| if (!std.ascii.isDigit(c)) return null;
    return if (publicHost(auth[0..colon])) auth[0..colon] else null;
}

fn publicHost(h: []const u8) bool {
    for (h) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '.')) return false;
    const dot = std.mem.lastIndexOfScalar(u8, h, '.') orelse return false;
    const top = h[dot + 1 ..];
    if (dot == 0 or top.len < 2) return false;
    if (!std.ascii.startsWithIgnoreCase(top, "xn--")) for (top) |c| if (!std.ascii.isAlphabetic(c)) return false;
    for ([_][]const u8{ "localhost", "local", "internal", "intranet", "lan", "home", "corp", "private", "localdomain", "arpa" }) |x| if (std.ascii.eqlIgnoreCase(top, x)) return false;
    return true;
}

pub fn publicIp(ip: [4]u8) bool {
    return switch (ip[0]) {
        0, 10, 127, 224...255 => false,
        100 => ip[1] & 0xc0 != 64,
        169 => ip[1] != 254,
        172 => ip[1] & 0xf0 != 16,
        192 => ip[1] != 168 and !(ip[1] == 0 and (ip[2] == 0 or ip[2] == 2)) and !(ip[1] == 88 and ip[2] == 99),
        198 => ip[1] & 0xfe != 18 and !(ip[1] == 51 and ip[2] == 100),
        203 => !(ip[1] == 0 and ip[2] == 113),
        else => true,
    };
}

pub fn whereIp(ip: [4]u8) []const u8 {
    return switch (ip[0]) {
        0, 127 => "this computer",
        10, 172 => "the local network",
        100 => "a VPN's or a provider's own network",
        169 => "link-local, where a cloud machine's metadata is too",
        192 => if (ip[1] == 168) "the local network" else "not a public address",
        else => "not a public address",
    };
}

pub fn publicIp6(ip: [16]u8) bool {
    const mapped = [_]u8{0} ** 10 ++ [_]u8{ 0xff, 0xff };
    const nat64 = [_]u8{ 0, 0x64, 0xff, 0x9b } ++ [_]u8{0} ** 8;
    if (std.mem.eql(u8, ip[0..12], &mapped) or std.mem.eql(u8, ip[0..12], &nat64)) return publicIp(ip[12..16].*);
    return switch (std.mem.readInt(u16, ip[0..2], .big)) {
        0x2001 => ip[2] >= 2 and !(ip[2] == 0x0d and ip[3] == 0xb8),
        0x2002 => false,
        0x3fff => ip[2] >= 0x10,
        else => ip[0] & 0xe0 == 0x20,
    };
}

fn leadsToPublic(host: []const u8) bool {
    return @import("dns.zig").everyAddressIs(host, publicIp6) catch false;
}

fn repoHost(u: []const u8) ?[]const u8 {
    if (webHost(u)) |h| return h;
    const ssh = std.mem.startsWith(u8, u, "ssh://");
    const r = if (ssh) u["ssh://".len..] else u;
    if (std.mem.indexOfAny(u8, r, if (ssh) "[%" else "[") != null) return null;
    const at = std.mem.indexOfScalar(u8, r, '@') orelse return if (ssh) hostOf(r) else null;
    for (r[0..at], 0..) |c, i| if (!(std.ascii.isAlphanumeric(c) or c == '_' or (c == '-' and i > 0))) return null;
    if (at == 0) return null;
    const rest = r[at + 1 ..];
    if (ssh) return hostOf(rest);
    const colon = std.mem.indexOfScalar(u8, rest, ':') orelse return null;
    if (std.mem.startsWith(u8, rest[colon..], "::") or std.mem.indexOf(u8, rest, "://") != null) return null;
    return if (publicHost(rest[0..colon])) rest[0..colon] else null;
}

fn realProgram(name: []const u8) ?[]const u8 {
    if (has("cd echo false pwd true", name)) return null;
    if (sandbox.backend == .docker) return other_program;
    var folders = std.mem.splitScalar(u8, sys.getenv("PATH") orelse return no_program, ':');
    while (folders.next()) |f| {
        var pb: [4200]u8 = undefined;
        var at: [4400]u8 = undefined;
        if (f.len == 0) return other_program;
        const path = std.fmt.bufPrint(&pb, "{s}/{s}", .{ f, name }) catch return other_program;
        const real = sandbox.outOfReach(path, &at) orelse return other_program;
        if (sandbox.kindOf(real) != linux.S.IFREG) continue;
        var zb: [4200]u8 = undefined;
        if (linux.errno(linux.access(sys.z(&zb, real), linux.X_OK)) != .SUCCESS) continue;
        return if (isItself(name, path, real)) null else other_program;
    }
    return no_program;
}

fn isItself(name: []const u8, path: []const u8, real: []const u8) bool {
    for ([_][]const u8{ path, real }) |p| if (std.mem.indexOf(u8, p, "/shims/") != null) return false;
    const base = std.fs.path.basename(real);
    const rest = std.mem.cutPrefix(u8, base, name);
    if (!has("busybox toybox coreutils", base) and (rest == null or std.mem.indexOfNone(u8, rest.?, "0123456789.-") != null)) return false;
    var b: [4]u8 = undefined;
    return !sandbox.hidden(real) and std.mem.eql(u8, sys.readFile(real, &b) catch return false, "\x7fELF");
}

pub const system: Here = .{ .public = leadsToPublic, .program = realProgram, .settings_open = sandbox.settingsOpen };
