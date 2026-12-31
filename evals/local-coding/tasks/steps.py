"""Short names for the tool calls a task's scripts are made of."""


def read(path):
    return {"tool": "Read", "input": {"file_path": "{repo}/" + path}}


def write(path, text):
    return {"tool": "Write", "input": {"file_path": "{repo}/" + path, "content": text[1:] if text.startswith("\n") else text}}


def edit(path, old, new, every=False):
    given = {"file_path": "{repo}/" + path, "old_string": old, "new_string": new}
    if every:
        given["replace_all"] = True
    return {"tool": "Edit", "input": given}


def bash(command):
    return {"tool": "Bash", "input": {"command": command}}


def commit(message, *paths):
    return bash("git add %s && git commit -q --no-verify -m '%s'" % (" ".join(paths) or "-u", message))


def done(text="Done; tests pass."):
    return {"text": text}
