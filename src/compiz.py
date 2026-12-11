"""Supervise a private Phoenix display and a Compiz-capable Xephyr client."""
import os
from pathlib import Path
import select
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time

phoenix = Path(sys.argv[1])
runtime = phoenix.parent.parent / "lib/phoenix-compiz/usr"
display = ":4"
sockets = Path("/tmp/.X11-unix")


def stop(child):
    if child.poll() is None:
        child.terminate()
        try:
            child.wait(timeout=3)
        except subprocess.TimeoutExpired:
            child.kill()
            child.wait()


def private_socket(listener):
    listener.setblocking(False)
    old_mask = os.umask(0o077)
    try:
        for number in range(104, 204):
            path = sockets / f"X{number}"
            if Path(f"/tmp/.X{number}-lock").exists():
                continue
            # XCB tries abstract sockets before filesystem sockets.
            try:
                with socket.socket(socket.AF_UNIX) as probe:
                    probe.bind(bytes([0]) + os.fsencode(path))
                listener.bind(str(path))
            except OSError:
                continue
            return path, f":{number}"
        raise SystemExit("Phoenix could not reserve a private X socket")
    finally:
        os.umask(old_mask)


def config_environment(env):
    # Keep the same INI profile when CCSM is opened from the nested desktop.
    profile = Path(os.environ.get("PHOENIX_COMPIZ_PROFILE", Path.home() / ".config/phoenix/compiz"))
    lib = runtime / "lib/x86_64-linux-gnu"
    plugins = lib / "compiz"
    profile.mkdir(mode=0o700, parents=True, exist_ok=True)
    for link, target in {
        ".compiz-1/plugins": plugins,
        ".compizconfig/backends": lib / "compizconfig/backends",
        ".compiz-1/metadata": runtime / "share/compiz",
    }.items():
        path = profile / link
        path.parent.mkdir(exist_ok=True)
        if not path.is_symlink():
            path.symlink_to(target)
    cfg = profile / ".config/compiz-1/compizconfig"
    cfg.mkdir(parents=True, exist_ok=True)
    defaults = "core;ccp;composite;opengl;inotify;move;resize;place;wobbly;"
    if (runtime / "bin/emerald").exists():
        defaults += "decor;"
    for name, content in {
        "config": "[general_phoenix]\nbackend = ini\nprofile = Phoenix\nplugin_list_autosort = true\n",
        "Phoenix.ini": f"[core]\ns0_active_plugins = {defaults}\n",
    }.items():
        try:
            with (cfg / name).open("x") as f:
                f.write(content)
        except FileExistsError:
            pass
    return dict(env, HOME=str(profile), XDG_CONFIG_HOME=str(profile / ".config"),
                XDG_CACHE_HOME=str(profile / ".cache"), COMPIZ_CONFIG_PROFILE="Phoenix",
                COMPIZ_METADATA_PATH=str(runtime / "share/compiz"), GDK_BACKEND="x11",
                LD_LIBRARY_PATH=f"{lib}:{plugins}", DISPLAY=display,
                PYTHONPATH=str(runtime / "lib/python3/dist-packages"),
                PHOENIX_CCSM_SHARE=str(runtime / "share"),
                XDG_DATA_DIRS=f"{runtime}/share:/usr/local/share:/usr/share")


def prepare_emerald(config, runtime):
    config.mkdir(exist_ok=True)
    defaults = runtime / "share/emerald"
    if not (config / "settings.ini").exists():
        shutil.copy2(defaults / "settings.ini", config)
    # Emerald can leave an empty theme directory after a failed startup.
    if not (config / "theme/theme.ini").exists():
        for source in sorted((defaults / "theme").iterdir(), key=lambda f: f.name == "theme.ini"):
            target = config / "theme" / source.name
            target.parent.mkdir(exist_ok=True)
            if not target.exists():
                shutil.copy2(source, target)
    engines = config / "engines"
    if not engines.exists() and not engines.is_symlink():
        engines.symlink_to(runtime / "lib/emerald/engines")


def run(home, listener, parent):
    env = os.environ.copy()
    if not Path("/dev/dri").exists() and Path("/usr/share/glvnd/egl_vendor.d/50_mesa.json").exists():
        env.setdefault("__EGL_VENDOR_LIBRARY_FILENAMES", "/usr/share/glvnd/egl_vendor.d/50_mesa.json")
        env.setdefault("LIBGL_ALWAYS_SOFTWARE", "1")
    # Xephyr uses Mesa GLX even on hosts configured to force NVIDIA.
    client_env = dict(env, __GLX_VENDOR_LIBRARY_NAME="mesa")
    compiz = shutil.which("compiz")
    wm_env = dict(client_env, DISPLAY=display, HOME=str(home), XDG_CONFIG_HOME=str(home / ".config"),
                  DBUS_SESSION_BUS_ADDRESS="disabled:", SESSION_MANAGER="")
    if (runtime / "bin/compiz").is_file():
        compiz = runtime / "bin/compiz"
        if (runtime / "bin/ccsm").exists():
            wm_env = config_environment(wm_env)
        else:
            lib = runtime / "lib/x86_64-linux-gnu"
            plugins = lib / "compiz"
            (home / ".compiz-1").mkdir()
            (home / ".compiz-1/plugins").symlink_to(plugins)
            wm_env.update(LD_LIBRARY_PATH=f"{lib}:{plugins}", XDG_DATA_DIRS=f"{runtime}/share:/usr/share")
    if not compiz or not shutil.which("Xephyr"):
        raise SystemExit("Phoenix needs Xephyr and Compiz with the default plugins for --compiz")
    children = []
    try:
        listener.listen(128)
        children.append(subprocess.Popen([phoenix, "--private-listener"], stdin=listener, env=env))
        listener.close()
        # Only launch the WM after our own server confirms its display number.
        read_fd, write_fd = os.pipe()
        try:
            children.append(subprocess.Popen(
                ["Xephyr", display, "-displayfd", str(write_fd), "-screen", "1920x1080",
                 "-sw-cursor", "-no-host-grab", "-nolisten", "tcp", "-noreset"],
                env=dict(client_env, DISPLAY=parent), pass_fds=(write_fd,)))
        finally:
            os.close(write_fd)
        with os.fdopen(read_fd, "rb") as ready:
            if not select.select([ready], [], [], 15)[0] or ready.readline() != b"4\n":
                raise SystemExit("Phoenix could not start its nested server on :4")
        extra_plugins = []
        emerald = runtime / "bin/emerald"
        if emerald.is_file():
            prepare_emerald(Path(wm_env["HOME"]) / ".emerald", runtime)
            decorator_env = dict(wm_env, GDK_BACKEND="x11", GSETTINGS_BACKEND="memory",
                LD_LIBRARY_PATH=f"{runtime}/lib:{wm_env.get('LD_LIBRARY_PATH', '')}")
            children.append(subprocess.Popen(["dbus-run-session", "--", emerald], env=decorator_env))
            extra_plugins.append("decor")
        children.append(subprocess.Popen(
            ([compiz, "--sm-disable", "ccp"] if (runtime / "bin/ccsm").exists() else
             [compiz, "--no-auto-add-ccp", "--sm-disable", "composite", "opengl", "move", "resize", "place", "wobbly", *extra_plugins]),
            env=wm_env))
        print("Phoenix with Compiz on :4. Run applications with DISPLAY=:4", flush=True)
        while all(child.poll() is None for child in children):
            time.sleep(0.2)
        for child in children:
            if child.returncode:
                raise SystemExit(f"{child.args[0]} exited with status {child.returncode}")
    finally:
        signal.signal(signal.SIGINT, signal.SIG_IGN)
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        for child in reversed(children):
            stop(child)


def shutdown(*_):
    raise SystemExit(0)


if sys.argv[2:] == ["--ccsm"]:
    if not (runtime / "bin/ccsm").exists():
        raise SystemExit("The Phoenix runtime is missing CCSM")
    env = config_environment(os.environ)
    env["GSETTINGS_BACKEND"] = "memory"
    os.execvpe("dbus-run-session", ["dbus-run-session", "--", "/usr/bin/python3", str(runtime / "bin/ccsm")], env)

if not os.environ.get("DISPLAY"):
    raise SystemExit("Phoenix requires a host X display")
if (sockets / "X4").exists() or Path("/tmp/.X4-lock").exists():
    raise SystemExit("Display :4 is already in use or has a stale socket. Leaving it untouched.")
signal.signal(signal.SIGTERM, shutdown)
signal.signal(signal.SIGINT, shutdown)
with tempfile.TemporaryDirectory(prefix="phoenix-") as directory, socket.socket(socket.AF_UNIX) as listener:
    path, parent = private_socket(listener)
    try:
        run(Path(directory), listener, parent)
    finally:
        path.unlink(missing_ok=True)
