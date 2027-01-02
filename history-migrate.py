#!/usr/bin/env python3
"""One-time copy of a workspace's own history out of the shared host stores.

codebox.sh runs this in a short-lived container from the codebox image when a
workspace first starts with HISTORY_ISOLATION=workspace. It only reads the
shared stores and writes a new per-workspace copy; the shared stores are left
untouched, so HISTORY_ISOLATION=shared still sees everything.

  opencode SRC DST WORKSPACE   OpenCode data dir: the sessions under WORKSPACE
  claude   SRC DST WORKSPACE   Claude Code config dir: the history of WORKSPACE
                               and its subdirectories (adds to an existing DST)
  state    DIR WORKSPACE       OpenCode state dir: drop other projects' entries

WORKSPACE is the workspace path inside the container, which is the directory
OpenCode and Claude Code record for each session. For "claude" the workspace
should be mounted (read-only) at that path, to resolve subdirectory folders.
"""

import json
import os
import re
import shutil
import sqlite3
import sys


def inside(path, workspace):
    return isinstance(path, str) and (path == workspace or path.startswith(workspace.rstrip("/") + "/"))


def columns(db, table):
    return [r[1] for r in db.execute(f"PRAGMA table_info('{table}')")]


def tables(db):
    return [r[0] for r in db.execute(
        "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'")]


def has_table(db, table):
    return table in tables(db)


def copy_tree(src, dst):
    if os.path.isdir(src) and not os.path.exists(dst):
        shutil.copytree(src, dst, symlinks=True)


def copy_file(src, dst):
    if os.path.isfile(src) and not os.path.exists(dst):
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        shutil.copy2(src, dst)


def prune_opencode_db(path, workspace):
    """Delete every session outside WORKSPACE and what only they referenced.
    Returns (kept session ids, kept project ids)."""
    db = sqlite3.connect(path)
    db.execute("PRAGMA foreign_keys = ON")
    all_tables = tables(db)

    sessions = set()
    for table in ("session", "session_v2"):
        if table in all_tables:
            sessions |= {i for i, d in db.execute(f"SELECT id, directory FROM {table}") if inside(d, workspace)}
    projects = {"global"}
    for table in ("session", "session_v2"):
        if table in all_tables:
            projects |= {p for (i, p) in db.execute(f"SELECT id, project_id FROM {table}") if i in sessions}
    if "project" in all_tables:
        projects |= {i for i, w in db.execute("SELECT id, worktree FROM project") if inside(w, workspace)}

    db.execute("CREATE TEMP TABLE keep_session (id TEXT PRIMARY KEY)")
    db.executemany("INSERT INTO keep_session VALUES (?)", [(s,) for s in sessions])
    db.execute("CREATE TEMP TABLE keep_project (id TEXT PRIMARY KEY)")
    db.executemany("INSERT INTO keep_project VALUES (?)", [(p,) for p in projects])

    # Sessions first (their messages, parts and the like cascade), then any
    # other row tied to a dropped session or project, cascading or not.
    for table in ("session", "session_v2"):
        if table in all_tables:
            db.execute(f"DELETE FROM {table} WHERE id NOT IN (SELECT id FROM keep_session)")
    for table in all_tables:
        cols = columns(db, table)
        for col in ("session_id", "child_session_id"):
            if col in cols:
                db.execute(f"DELETE FROM '{table}' WHERE {col} IS NOT NULL "
                           f"AND {col} NOT IN (SELECT id FROM keep_session)")
    if "project" in all_tables:
        db.execute("DELETE FROM project WHERE id NOT IN (SELECT id FROM keep_project)")
    for table in all_tables:
        if table != "project" and "project_id" in columns(db, table):
            db.execute(f"DELETE FROM '{table}' WHERE project_id IS NOT NULL "
                       f"AND project_id NOT IN (SELECT id FROM keep_project)")
        if table not in ("session", "session_v2", "project") and "directory" in columns(db, table) \
                and "project_id" not in columns(db, table) and "session_id" not in columns(db, table):
            for (d,) in db.execute(f"SELECT DISTINCT directory FROM '{table}'").fetchall():
                if d is not None and not inside(d, workspace):
                    db.execute(f"DELETE FROM '{table}' WHERE directory = ?", (d,))

    # Event streams belong to a session or a project
    if "event_sequence" in all_tables:
        db.execute("DELETE FROM event_sequence WHERE aggregate_id LIKE 'ses\\_%' ESCAPE '\\' "
                   "AND aggregate_id NOT IN (SELECT id FROM keep_session)")
        if "project" in all_tables:
            db.execute("DELETE FROM event_sequence WHERE aggregate_id NOT LIKE 'ses\\_%' ESCAPE '\\' "
                       "AND aggregate_id GLOB '[0-9a-f]*' AND length(aggregate_id) = 40 "
                       "AND aggregate_id NOT IN (SELECT id FROM project)")
    if "event" in all_tables and "event_sequence" in all_tables:
        db.execute("DELETE FROM event WHERE aggregate_id NOT IN (SELECT aggregate_id FROM event_sequence)")

    # Content-addressed blobs no remaining row points to (instruction text can
    # be another project's AGENTS.md)
    if "instruction_blob" in all_tables:
        used = set()
        for table in ("instruction_state", "instruction_entry"):
            if table in all_tables:
                for row in db.execute(f"SELECT * FROM {table}"):
                    for value in row:
                        if isinstance(value, str):
                            used |= set(re.findall(r"[0-9a-f]{64}", value))
        for (h,) in db.execute("SELECT hash FROM instruction_blob").fetchall():
            if h not in used:
                db.execute("DELETE FROM instruction_blob WHERE hash = ?", (h,))
    for blob, ref in (("blob", "blob_ref"), ("codemode_repl_blob", "codemode_repl_blob_ref")):
        if blob in all_tables and ref in all_tables:
            db.execute(f"DELETE FROM {blob} WHERE hash NOT IN (SELECT hash FROM {ref})")
    if "tool_blob" in all_tables and "tool_state" in all_tables:
        used = set()
        for row in db.execute("SELECT baseline, changes FROM tool_state"):
            for value in row:
                if isinstance(value, str):
                    used |= set(re.findall(r"[0-9a-f]{64}", value))
        for (h,) in db.execute("SELECT hash FROM tool_blob").fetchall():
            if h not in used:
                db.execute("DELETE FROM tool_blob WHERE hash = ?", (h,))

    db.commit()
    problems = db.execute("PRAGMA foreign_key_check").fetchall()
    if problems:
        raise RuntimeError(f"foreign key check failed after pruning: {problems[:5]}")
    db.execute("VACUUM")
    db.close()
    return sessions, projects


def migrate_opencode(src, dst, workspace):
    os.makedirs(dst, exist_ok=True)
    src_db = os.path.join(src, "opencode.db")
    sessions, projects = set(), set()
    if os.path.isfile(src_db):
        dst_db = os.path.join(dst, "opencode.db")
        # The backup API takes a consistent snapshot even while other
        # containers are writing to the shared database
        source = sqlite3.connect(f"file:{src_db}?mode=ro", uri=True)
        target = sqlite3.connect(dst_db)
        source.backup(target)
        source.close()
        target.close()
        os.chmod(dst_db, 0o600)
        sessions, projects = prune_opencode_db(dst_db, workspace)
    for project in projects:
        copy_tree(os.path.join(src, "snapshot", project), os.path.join(dst, "snapshot", project))
        copy_tree(os.path.join(src, "shell", project), os.path.join(dst, "shell", project))
    for session in sessions:
        copy_file(os.path.join(src, "storage", "session_diff", session + ".json"),
                  os.path.join(dst, "storage", "session_diff", session + ".json"))
    copy_file(os.path.join(src, "storage", "migration"), os.path.join(dst, "storage", "migration"))
    print(f"   OpenCode: {len(sessions)} session(s) copied")


def claude_slug(path):
    return re.sub(r"[^a-zA-Z0-9]", "-", path)


def merge_tree(src, dst):
    """Copy SRC into DST, adding only what DST lacks; nothing is overwritten."""
    if not os.path.isdir(src) or os.path.islink(src):
        return
    os.makedirs(dst, exist_ok=True)
    for entry in os.scandir(src):
        target = os.path.join(dst, entry.name)
        if os.path.lexists(target) and not (entry.is_dir(follow_symlinks=False) and os.path.isdir(target)):
            continue
        if entry.is_symlink():
            os.symlink(os.readlink(entry.path), target)
        elif entry.is_dir():
            merge_tree(entry.path, target)
        elif entry.is_file():
            shutil.copy2(entry.path, target)


def recorded_cwd(project_dir):
    """The directory a session in PROJECT_DIR recorded, or None."""
    for name in sorted(os.listdir(project_dir)):
        if not name.endswith(".jsonl"):
            continue
        try:
            with open(os.path.join(project_dir, name), encoding="utf-8", errors="replace") as f:
                for _, line in zip(range(50), f):
                    try:
                        cwd = json.loads(line).get("cwd")
                    except (ValueError, AttributeError):
                        continue
                    if isinstance(cwd, str):
                        return cwd
        except OSError:
            continue
    return None


def has_subdir_slug(base, rest):
    """Whether BASE has a subdirectory whose relative path slugs to REST.
    Only entries whose slug is a prefix of REST are descended into."""
    try:
        entries = list(os.scandir(base))
    except OSError:
        return False
    for entry in entries:
        if not entry.is_dir(follow_symlinks=False):
            continue
        part = claude_slug(entry.name)
        if rest == part or (rest.startswith(part + "-") and has_subdir_slug(entry.path, rest[len(part) + 1:])):
            return True
    return False


def claude_projects(src, workspace):
    """Claude Code project folders of WORKSPACE and its subdirectories.
    Slugs are ambiguous ("/" and "-" both become "-"), so a folder other than
    the workspace's own is taken when its sessions recorded a directory inside
    the workspace or, without sessions (memory only), when a matching
    subdirectory exists in the workspace (mounted at WORKSPACE)."""
    slug = claude_slug(workspace)
    root = os.path.join(src, "projects")
    found = []
    for name in sorted(os.listdir(root)) if os.path.isdir(root) else []:
        path = os.path.join(root, name)
        if not os.path.isdir(path) or os.path.islink(path):
            continue
        if name == slug:
            found.append(name)
        elif name.startswith(slug + "-"):
            cwd = recorded_cwd(path)
            if cwd is not None:
                if inside(cwd, workspace) and claude_slug(cwd) == name:
                    found.append(name)
            elif has_subdir_slug(workspace, name[len(slug) + 1:]):
                found.append(name)
    return found


def migrate_claude(src, dst, workspace):
    """Copy the workspace's history into DST. DST may already hold a copy
    (made by an older version): only what it lacks is added."""
    os.makedirs(dst, exist_ok=True)
    session_ids = set()
    projects = claude_projects(src, workspace)
    for name in projects:
        project_src = os.path.join(src, "projects", name)
        merge_tree(project_src, os.path.join(dst, "projects", name))
        session_ids |= {n[:-6] for n in os.listdir(project_src) if n.endswith(".jsonl")}
        session_ids |= {n for n in os.listdir(project_src) if os.path.isdir(os.path.join(project_src, n))}
    for sid in session_ids:
        merge_tree(os.path.join(src, "file-history", sid), os.path.join(dst, "file-history", sid))
        merge_tree(os.path.join(src, "session-env", sid), os.path.join(dst, "session-env", sid))
    todos = os.path.join(src, "todos")
    if os.path.isdir(todos):
        for name in os.listdir(todos):
            if any(name.startswith(sid) for sid in session_ids):
                copy_file(os.path.join(todos, name), os.path.join(dst, "todos", name))

    kept, hashes = [], set()
    history = os.path.join(src, "history.jsonl")
    if os.path.isfile(history):
        with open(history, encoding="utf-8", errors="replace") as f:
            for line in f:
                try:
                    entry = json.loads(line)
                except ValueError:
                    continue
                if isinstance(entry, dict) and inside(entry.get("project"), workspace):
                    kept.append(line if line.endswith("\n") else line + "\n")
                    hashes |= set(re.findall(r'"contentHash"\s*:\s*"([^"]+)"', line))
    # Appended, never rewritten: running containers may have the file mounted
    dst_history = os.path.join(dst, "history.jsonl")
    present = set()
    if os.path.isfile(dst_history):
        with open(dst_history, encoding="utf-8", errors="replace") as f:
            present = {line.rstrip("\n") for line in f}
    kept = [line for line in kept if line.rstrip("\n") not in present]
    with open(dst_history, "a", encoding="utf-8") as f:
        f.writelines(kept)
    os.chmod(dst_history, 0o600)
    paste = os.path.join(src, "paste-cache")
    if os.path.isdir(paste):
        for name in os.listdir(paste):
            if os.path.splitext(name)[0] in hashes:
                copy_file(os.path.join(paste, name), os.path.join(dst, "paste-cache", name))
    print(f"   Claude Code: {len(projects)} project folder(s), {len(session_ids)} session(s), "
          f"{len(kept)} new prompt history entries")


def scrub_state(state, workspace):
    """Clean a per-workspace OpenCode state dir created before isolation; it
    was seeded from the shared state, so it can hold other projects' entries.
    Prompt history records no project, so it cannot be filtered."""
    removed = []
    prompts = os.path.join(state, "prompt-history.jsonl")
    if os.path.isfile(prompts):
        os.remove(prompts)
        removed.append("prompt history")
    frecency = os.path.join(state, "frecency.jsonl")
    if os.path.isfile(frecency):
        kept = []
        with open(frecency, encoding="utf-8", errors="replace") as f:
            for line in f:
                try:
                    entry = json.loads(line)
                except ValueError:
                    continue
                if isinstance(entry, dict) and inside(entry.get("path"), workspace):
                    kept.append(line if line.endswith("\n") else line + "\n")
        with open(frecency, "w", encoding="utf-8") as f:
            f.writelines(kept)
    tabs = os.path.join(state, "latest", "tui", "tabs.json")
    if os.path.isfile(tabs):
        try:
            with open(tabs, encoding="utf-8") as f:
                data = json.load(f)
            if isinstance(data, dict) and isinstance(data.get("cwd"), dict):
                data["cwd"] = {k: v for k, v in data["cwd"].items() if inside(k, workspace)}
                if isinstance(data.get("global"), dict):
                    data["global"]["tabs"] = []
                with open(tabs, "w", encoding="utf-8") as f:
                    json.dump(data, f)
        except (ValueError, OSError):
            os.remove(tabs)
    if removed:
        print(f"   OpenCode state: cleared {', '.join(removed)} (it may include other projects)")


def main(argv):
    if len(argv) == 5 and argv[1] == "opencode":
        migrate_opencode(argv[2], argv[3], argv[4])
    elif len(argv) == 5 and argv[1] == "claude":
        migrate_claude(argv[2], argv[3], argv[4])
    elif len(argv) == 4 and argv[1] == "state":
        scrub_state(argv[2], argv[3])
    else:
        print(__doc__, file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
