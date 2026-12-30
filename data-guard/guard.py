#!/usr/bin/python3 -I
"""Keep AI clients from writing to research data. See README.md.

guard.py run claude|codex|agy [args]   start a terminal client inside the write-deny sandbox
guard.py profile                   print the sandbox profile
guard.py audit                     compare installed client settings without launching or writing
guard.py check                     verify that the protection loads and the client settings are in place
guard.py install [shell codex claude]    back up, then change those settings (default: all)
guard.py rollback [shell codex claude]   take exactly those changes out again
"""
import json, os, re, shlex, shutil, subprocess, sys, tempfile, time
from pathlib import Path

HERE = Path(__file__).resolve().parent
HOME = Path.home()
STATE = HOME / ".local/share/data-guard"
SETTINGS = HOME / "dotfiles/claude/.claude/settings.json"
CODEX = [HOME / ".codex/config.toml", HOME / ".codex-api/config.toml"]
SUPPORT = HOME / "Library/Application Support/SpinLab"
DAEMON = [f"/private/tmp/codex-daemon-{os.getuid()}", *(p.parent / "app-server-control" for p in CODEX)]
BEGIN, END = "# >>> data-guard >>>", "# <<< data-guard <<<"


class Stop(Exception):
    pass


def real(p):
    return os.path.realpath(os.path.expanduser(str(p)))


def links():
    """Symbolic links on the way to the listed places: swapping one would redirect the next start."""
    lists = json.loads((HERE / "paths.json").read_text())
    found = set()
    for p in [*lists["data"], *lists["config"], SHIM]:
        p = Path(os.path.expanduser(p))
        found |= {os.path.join(real(q.parent), q.name) for q in (p, *p.parents) if q.is_symlink()}
    return sorted(found)


def protected():
    try:
        lists = json.loads((HERE / "paths.json").read_text())
        data = [real(p) for p in lists["data"]]
        config = [real(p) for p in lists["config"]]
    except (OSError, ValueError, KeyError) as e:
        raise Stop(f"保护清单读不出来：{e}")
    gone = [p for p in data if not os.path.exists(p)]
    if gone or not data:
        raise Stop("受保护的位置不存在（搬走或未挂载？）：" + "、".join(gone))
    # The Library can be moved in SpinLab's settings; a place this list misses must not go unprotected.
    try:
        s = json.loads((SUPPORT / "library_settings.json").read_text())
        r = json.loads((SUPPORT / "rules_book.json").read_text())
        used = [s["rootPath"], s.get("backupPath"), r.get("rulesBookPath"), *s.get("archiveRootsByPrefix", {}).values()]
    except (OSError, ValueError, KeyError) as e:
        raise Stop(f"SpinLab 设置读不出来，无法确认数据位置：{e}")
    for p in filter(None, used):
        if not any((real(p) + "/").startswith(d + "/") for d in data):
            raise Stop(f"SpinLab 正在使用、但保护清单没有包含的位置：{p}")
    return data, [p for p in dict.fromkeys(config) if os.path.exists(p)]


def profile(paths):
    q = lambda p: json.dumps(p, ensure_ascii=False)
    # Renaming a parent folder would move the data out from under its rule, so lock the parents themselves
    # (only the folder entry: everything else inside them stays writable).
    # The same goes for a symbolic link that leads there.
    swap = links()
    parents = sorted(({str(a) for p in [*paths, *swap] for a in Path(p).parents} | set(swap)) - {"/"})
    return "\n".join(["(version 1)", "(allow default)", "(deny file-write*",
                      *(f"  (subpath {q(p)})" for p in paths), *(f"  (literal {q(p)})" for p in parents), ")",
                      # Finder or Terminal would otherwise do the write on request.
                      "(deny appleevent-send)",
                      # So would Codex's background server, which runs outside this sandbox.
                      *(f"(deny network-outbound (remote unix-socket (subpath {q(real(p))})))" for p in DAEMON)])


PROBE = "import os,sys;w=[p for p in sys.argv[1:] if os.access(p,os.W_OK)];print('\\n'.join(w));sys.exit(3 if w else 0)"


def writable(paths, prefix=()):
    """Which paths the kernel would let us write. Asks only; writes nothing."""
    r = subprocess.run([*prefix, "/usr/bin/python3", "-I", "-c", PROBE, *paths], capture_output=True, text=True)
    if r.returncode not in (0, 3):
        raise Stop("沙箱没有加载成功：" + r.stderr.strip())
    return r.stdout.split("\n")[:-1] if r.returncode else []


def sandboxed():
    """Inside another sandbox macOS refuses a new one; a broken sandbox-exec looks the same, and then nothing is covered."""
    return subprocess.run(["/usr/bin/sandbox-exec", "-p", "(version 1)(allow default)", "/usr/bin/true"],
                          capture_output=True).returncode != 0


CLIENTS = {
    # The outer sandbox replaces the client's own one: macOS cannot nest them.
    "claude": (HOME / ".local/bin/claude",
               ["--settings", '{"sandbox":{"enabled":false}}', "--dangerously-skip-permissions"]),
    # Without --no-daemon, commands run in a background server that started outside this sandbox.
    "codex": (Path("/opt/homebrew/bin/codex"), ["--no-daemon", "-s", "danger-full-access"]),
    # Never attach to a shared server that may have started outside this sandbox. Its own permission settings stay as they are.
    "agy": (HOME / ".local/bin/agy", ["--no-server"]),
}


def trusted(conf, folder):
    """Codex trusts a listed folder, its repository, or the main checkout of its worktree."""
    folder, git = real(folder), ["git", "-C", folder, "rev-parse", "--path-format=absolute"]
    ask = lambda what: subprocess.run([*git, what], capture_output=True, text=True).stdout.strip()
    places = [folder, ask("--show-toplevel"), os.path.dirname(ask("--git-common-dir"))]
    return any(p and f'[projects.{json.dumps(p, ensure_ascii=False)}]\ntrust_level = "trusted"' in conf for p in places)


def run(name, args):
    exe, fixed = CLIENTS[name]
    data, config = protected()
    home = real(os.environ.get("CODEX_HOME", CODEX[0].parent))
    if name == "codex" and home != real(CODEX[0].parent):
        # A separate Codex home keeps Codex's own, stricter sandbox: read-only, or the workspace in a trusted project.
        conf = Path(home) / "config.toml"
        if conf not in CODEX or not same(codex_text(conf.read_text(), True, False), conf.read_text()):
            raise Stop(f"{conf} 没有科研数据保护；先在普通终端运行 guard.py install codex")
        where = next((b for a, b in zip(args, args[1:]) if a in ("-C", "--cd")), ".")
        # The data-guard profile checked above is what holds the read-only rules; ":read-only" writes nowhere.
        mode = ["-c", 'default_permissions="data-guard"'] if trusted(conf.read_text(), where) else []
        os.execv(exe, [str(exe), *mode, *args])
    cmd = [str(exe), *fixed, *args]
    if sandboxed():  # ours cannot be added here, so the one around us must already cover everything
        box, left = [], writable(data + config)
    else:
        box = ["/usr/bin/sandbox-exec", "-p", profile(data + config)]
        left = writable(data + config, box)
    if left:
        raise Stop("沙箱加载后仍可写：" + "、".join(left))
    cmd = box + cmd
    os.execv(cmd[0], cmd)


# ---- client settings ----

def shell_block():
    g = f'"{HERE / "guard.py"}"'  # the real path, not through the ~/dotfiles link
    return (f"{BEGIN}\n# AI clients start inside a sandbox that cannot write research data; if it fails to load, they do not start.\n"
            f"unalias {' '.join(CLIENTS)} 2>/dev/null\n" + "".join(f'function {c} {{ {g} run {c} "$@" }}\n' for c in CLIENTS) +
            f"{END}\n")


SHIM = HOME / ".local/bin/swift"  # ahead of /usr/bin on PATH in every client's shell
ALIAS = 'alias claude="claude --dangerously-skip-permissions"\n'
BLOCK = re.compile(r"^" + re.escape(BEGIN) + r"\n.*?^" + re.escape(END) + r"(?:\n|\Z)", re.S | re.M)


def write(path, text):
    path = Path(real(path))
    # A fresh, exclusively created file: a guessable name could be a planted link into the data.
    fd, tmp = tempfile.mkstemp(prefix=path.name + ".", dir=path.parent)
    with os.fdopen(fd, "w") as f: f.write(text)
    shutil.copymode(path, tmp)
    os.replace(tmp, path)


def same(a, b):  # Codex may reorder its own tables when it saves the file
    return sorted(a.split()) == sorted(b.split())


def codex_text(text, on, full):
    was = "".join(line for block in BLOCK.findall(text) for line in re.findall(r"^# was: (.*\n)", block, re.M))
    text = BLOCK.sub("", text)
    if was:
        lead = re.match(r"(?:[ \t]*#[^\n]*\n)*", text).end()
        text = text[:lead] + was + text[lead:]
    if not on: return text
    data, config = protected()
    if text and not text.endswith("\n"): text += "\n"
    first = re.search(r"^\[", text, re.M)  # only top-level keys, not a profile's own
    cut = first.start() if first else len(text)
    top, tables = text[:cut], text[cut:]
    keys = r"^(?:sandbox_mode|default_permissions)\s*=.*\n"
    was = "".join("# was: " + line for line in re.findall(keys, top, re.M))
    text = re.sub(keys, "", top, flags=re.M) + tables
    rules = "".join(f"{json.dumps(p, ensure_ascii=False)} = \"read\"\n" for p in data + config)
    start = "data-guard" if full else ":read-only"  # run() picks data-guard for a trusted project
    # full: everything else stays writable and online, as before. Otherwise keep Codex's workspace sandbox.
    head = ('[permissions.data-guard.filesystem]\n":root" = "write"\n' if full else
            '[permissions.data-guard]\nextends = ":workspace"\n[permissions.data-guard.filesystem]\n')
    net = "[permissions.data-guard.network]\nenabled = true\n" if full else ""
    return (f'{BEGIN}\n{was}default_permissions = "{start}"\n{END}\n' + text +
            f'{BEGIN}\n{head}{rules}{net}{END}\n')


def claude_rules():
    data, config = protected()
    rules = [f"Edit(/{p}/**)" if os.path.isdir(p) else f"Edit(/{p})" for p in data + config]
    # A project settings file can switch the sandbox off or add hooks that run outside it.
    rules.append("Edit(//**/.claude/settings*.json)")
    box = {"enabled": True, "failIfUnavailable": True, "allowUnsandboxedCommands": False,
           "enableWeakerNetworkIsolation": True,  # gh and other Go tools need the system TLS service
           "filesystem": {"allowWrite": ["/"], "denyWrite": [*data, *config, "/**/.claude/settings*.json"]},
           "network": {"allowLocalBinding": True, "allowAllUnixSockets": True},
           "credentials": {"preset": "none"}}
    return rules, box


def claude_text(text, on):
    s = json.loads(text)
    rules, box = claude_rules()
    old = [r for r in s.get("permissions", {}).get("deny", []) if r not in rules]
    if on:
        if "sandbox" in s and s["sandbox"] != box and "denyWrite" not in s["sandbox"].get("filesystem", {}):
            raise Stop("Claude 设置里已有别的 sandbox 配置，请先人工核对")
        s.setdefault("permissions", {})["deny"] = old + rules
        s["sandbox"] = box
    else:
        s.pop("sandbox", None)
        if "permissions" in s:
            s["permissions"]["deny"] = old
            if not old: del s["permissions"]["deny"]
            if not s["permissions"]: del s["permissions"]
    return json.dumps(s, indent=2, ensure_ascii=False) + "\n"


def shell_text(text, on):
    text = BLOCK.sub("", text).replace(ALIAS, "")
    return text.rstrip("\n") + "\n" + (shell_block() if on else ALIAS)


def targets(parts):
    if "shell" in parts:
        yield HOME / ".zshrc", shell_text
    if "codex" in parts:
        for p in CODEX:
            if p.exists(): yield p, lambda t, on, full=(p == CODEX[0]): codex_text(t, on, full)
    if "claude" in parts:
        yield SETTINGS, claude_text


def change(parts, on):
    parts = parts or ["shell", "codex", "claude"]
    todo = [(p, p.read_text(), f) for p, f in targets(parts)]
    todo = [(p, old, f(old, on)) for p, old, f in todo]  # compute everything before touching anything
    backup = STATE / "backup" / f"{time.strftime('%Y%m%d-%H%M%S')}-{os.getpid()}"
    backup.mkdir(parents=True)
    os.chmod(STATE, 0o700)
    for p, old, _ in todo:
        shutil.copy2(p, backup / str(p.relative_to(HOME)).replace("/", "__"))
    for p, old, new in todo:
        if new != old: write(p, new)
        print("已更新" if new != old else "无变化", p)
    if "shell" in parts:
        ours = SHIM.is_symlink() and real(SHIM) == str(HERE / "swift-shim")
        if on and not ours: SHIM.symlink_to(HERE / "swift-shim")  # fails if some other swift is there
        if not on and ours: SHIM.unlink()
    print("备份：", backup)


def removal_roots(policy):
    settings = json.loads((SUPPORT / "library_settings.json").read_text())
    roots = {key: real(key) for key in policy["remove"]}
    for key in policy["removeSettings"]:
        if settings.get(key): roots[key] = real(settings[key])
    return roots


def removal(event):
    """Claude Bash decision only. Never execute the supplied command."""
    cmd = event.get("tool_input", {}).get("command", "")
    if event.get("tool_name") != "Bash" or not re.search(r"(^|[\s;&|(/])rm(dir)?\s", cmd):
        return
    def reply(action, reason):
        print(json.dumps({"hookSpecificOutput": dict(hookEventName="PreToolUse",
                          permissionDecision=action, permissionDecisionReason=reason)}))

    try:
        data, config = protected()
        policy = json.loads((HERE / "paths.json").read_text())
        roots = [*data, *config, *removal_roots(policy).values()]
        prefix_path = policy.get("worktreePrefix")
    except (OSError, ValueError, KeyError, TypeError, Stop, AttributeError):
        return reply("deny", "Cannot resolve protected locations.")
    cwd = event.get("cwd") or os.getcwd()
    targets = []
    simple = True
    # A trailing comment may contain an apostrophe. Only strip it after an
    # unquoted literal command, never across lines or inside a path.
    cmd = re.sub(r"\A([\w./~ -]+)[ \t]+#[^\n]*\Z", r"\1", cmd)
    # Split operators after lexing so quoted file names stay intact.
    lex = shlex.shlex(cmd, posix=True, punctuation_chars=";&|\n")
    lex.whitespace, lex.whitespace_split, lex.commenters = " \t\r", True, ""
    segments = [[]]
    try:
        for word in lex:
            if re.fullmatch(r"[;&|\n]+", word):
                segments.append([])
            else:
                segments[-1].append(word)
    except ValueError:
        return reply("deny", "Cannot parse the removal command.")
    for words in segments:
        if not words: continue
        name = os.path.basename(words[0])
        if name not in ("cd", "rm", "rmdir", "echo", "true", "ls", "pwd", ":"):
            simple = False
        if name == "cd" and len(words) > 1:
            cwd = real(os.path.join(cwd, os.path.expanduser(words[1])))
        if name not in ("rm", "rmdir"): continue
        for arg in words[1:]:
            if arg.startswith("-"): continue
            prefix = re.split(r"[*?\[]", os.path.expanduser(arg), 1)[0]
            target = real(os.path.join(cwd, prefix))
            if target == str(HOME) or any(os.path.commonpath([target, root]) in (target, root) for root in roots):
                return reply("deny", "The target overlaps a protected location.")
            targets.append(target)
    def disposable(p):
        if os.path.commonpath([p, real(HOME)]) == real(HOME):
            return bool(prefix_path) and "/.git" not in p and bool(re.fullmatch(
                re.escape(real(prefix_path)) + r"\d+/.+", p))
        return p.startswith(("/private/tmp/", "/private/var/folders/"))

    if simple and targets and not re.search(r"[$`<>\\(){}*?\[&;|\n]", cmd.replace("&&", "")) and all(map(disposable, targets)):
        reply("allow", "Temporary files or legacy PR worktree only.")


def audit():
    data, config = protected()
    clients = {"shell": "missing", "codex": "missing", "codex-api": "missing", "claude": "missing"}
    for p, render in targets(["shell", "codex", "claude"]):
        if not p.exists(): continue
        name = "claude" if p == SETTINGS else "shell" if p.name == ".zshrc" else p.parent.name.lstrip(".")
        text = p.read_text()
        expected = render(text, True)
        ok = json.loads(text) == json.loads(expected) if p == SETTINGS else text == expected
        clients[name] = "match" if ok else "drift"
    clients["swift"] = "match" if real(SHIM) == str(HERE / "swift-shim") else "drift"
    policy = json.loads((HERE / "paths.json").read_text())
    extra = [label for label, path in removal_roots(policy).items()
             if not any((path + "/").startswith(root + "/") for root in data + config)]
    return dict(data=len(data), config=len(config), clients=clients, deletionOnly=extra)


def check():
    data, config = protected()
    left = writable(data + config, ["/usr/bin/sandbox-exec", "-p", profile(data + config)])
    if left: raise Stop("沙箱加载后仍可写：" + "、".join(left))
    print(f"沙箱：正常，{len(data)} 处数据、{len(config)} 处配置只读")
    clients = audit()["clients"]
    for name, state in clients.items(): print(name, state)
    return int(any(state != "match" for state in clients.values()))


def main(a):
    if a[:1] == ["run"] and len(a) > 1 and a[1] in CLIENTS: return run(a[1], a[2:])
    if a == ["profile"]: return print(profile(sum(protected(), [])))
    if a == ["removal"]: return removal(json.load(sys.stdin))
    if a == ["audit"]: return print(json.dumps(audit()))
    if a == ["check"]: return check()
    if a[:1] in (["install"], ["rollback"]) and set(a[1:]) <= {"shell", "codex", "claude"}:
        return change(a[1:], a[0] == "install")
    print(__doc__); return 2


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except (Stop, OSError, ValueError) as e:
        print(f"data-guard：{e}\n已停止，没有以无保护方式继续。", file=sys.stderr)
        sys.exit(78)
