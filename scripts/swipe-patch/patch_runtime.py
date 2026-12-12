import base64
import hashlib
import lzma
from pathlib import Path, PurePosixPath
import plistlib
import re
import stat
import struct
import subprocess
import sys
import tempfile


UNDO_KEY = "BetterCmdTabSwipeUndo"
BUNDLE_ID = "pro.bettercmdtab.BetterCmdTab"
EXECUTABLE = "MacOS/BetterCmdTab"
PLIST = "Info.plist"
SIGNATURE = "_CodeSignature/CodeResources"
TICKET = "CodeResources"
UPDATER = "Resources/BetterCmdTabLocalBuild_BetterUpdater.bundle/"
REQUIRED = {PLIST, EXECUTABLE, SIGNATURE, TICKET}
LITERAL = 0xFFFFFFFF
APPLE_SIGNATURE = (
    'anchor apple generic and identifier "pro.bettercmdtab.BetterCmdTab" '
    'and certificate leaf[subject.OU] = "N529W98U62"'
)


def allowed_path(name):
    parts = PurePosixPath(name).parts
    return (
        bool(parts) and str(PurePosixPath(name)) == name
        and all(part not in ("/", ".", "..") for part in parts)
        and (name in REQUIRED or name.startswith(UPDATER) or re.fullmatch(
            r"Resources/[A-Za-z0-9-]+\.lproj/(Localizable|InfoPlist)\.strings", name
        ))
    )


def path_under(root, name):
    if not allowed_path(name):
        raise ValueError(f"Недопустимый путь внутри приложения: {name}")
    path = root
    for part in PurePosixPath(name).parts:
        path /= part
        if path.is_symlink():
            raise ValueError(f"Обнаружена символическая ссылка: {name}")
    return path


def file_state(path):
    if not path.exists():
        return None
    if not path.is_file():
        raise ValueError(f"Ожидался файл: {path.name}")
    return {"data": path.read_bytes(), "mode": stat.S_IMODE(path.stat().st_mode)}


def digest(state):
    return hashlib.sha256(state["data"]).hexdigest() if state is not None else ""


def decode_delta(old, code, size):
    result = bytearray()
    position = 0
    while position < len(code):
        length, offset = struct.unpack_from("<II", code, position)
        position += 8
        if not length or len(result) + length > size:
            raise ValueError("Повреждён размер блока патча.")
        if offset == LITERAL:
            end = position + length
            if end > len(code):
                raise ValueError("Данные патча неполные.")
            result.extend(code[position:end])
            position = end
        else:
            if offset + length > len(old):
                raise ValueError("Блок патча выходит за границы файла.")
            result.extend(old[offset:offset + length])
    if len(result) != size:
        raise ValueError("Данные патча неполные.")
    return bytes(result)


def verify_signature(app, *, original):
    command = ["/usr/bin/codesign", "--verify", "--deep", "--strict"]
    if original:
        command.append(f"-R={APPLE_SIGNATURE}")
    subprocess.run(command + [app], check=True)


def replace(app, edits, validate):
    contents = app / "Contents"
    recovery = Path(tempfile.mkdtemp(prefix=".BetterCmdTab-transaction.", dir=app.parent))
    changed = []
    created_directories = set()
    keep_recovery = False
    try:
        # A failed write or signature check must restore the former files.
        for index, (name, state) in enumerate(edits.items()):
            target = path_under(contents, name)
            saved = recovery / f"previous-{index}"
            if target.exists():
                target.rename(saved)
            changed.append((target, saved))
            if state is not None:
                parent = target.parent
                while not parent.exists():
                    created_directories.add(parent)
                    parent = parent.parent
                target.parent.mkdir(parents=True, exist_ok=True)
                pending = recovery / "next"
                pending.write_bytes(state["data"])
                pending.chmod(state["mode"])
                pending.rename(target)
        validate()
    except BaseException:
        try:
            for target, saved in reversed(changed):
                target.unlink(missing_ok=True)
                if saved.exists():
                    saved.rename(target)
            for directory in sorted(created_directories, key=lambda p: len(p.parts), reverse=True):
                directory.rmdir()
        except OSError as error:
            keep_recovery = True
            raise RuntimeError(f"Не удалось вернуть некоторые файлы. Они сохранены в {recovery}.") from error
        raise
    finally:
        if not keep_recovery:
            for item in recovery.iterdir():
                item.unlink()
            recovery.rmdir()


def install(app, packed):
    contents = app / "Contents"
    info_path = path_under(contents, PLIST)
    previous_info = plistlib.loads(info_path.read_bytes())
    previous = read_undo(previous_info) if UNDO_KEY in previous_info else None
    previous_paths = set(previous["paths"]) if previous else set()
    previous_files = previous["files"] if previous else {}
    manifest = plistlib.loads(lzma.decompress(base64.b85decode("".join(packed.split()))))
    originals = {}
    # When updating, recover the original bytes from the current patch in memory.
    # Revert any paths the old patch changed and the new patch does not touch.
    edits = {name: previous_files.get(name) for name in previous_paths - manifest["files"].keys()}
    for name, entry in manifest["files"].items():
        target = path_under(contents, name)
        state = previous_files.get(name) if name in previous_paths else file_state(target)
        if digest(state) != entry["before"]:
            raise ValueError(f"Патч не подходит к содержимому {name}. Приложение осталось прежним.")
        if state is not None:
            originals[name] = state
        if "delta" in entry:
            old = state["data"] if state is not None else b""
            new = decode_delta(old, entry["delta"], entry["size"])
            edits[name] = {"data": new, "mode": entry["mode"]}
        else:
            edits[name] = None

    if not REQUIRED.issubset(edits) or edits[PLIST] is None or edits[EXECUTABLE] is None:
        raise ValueError("Патч неполный.")
    verify_signature(app, original=previous is None)
    undo = {"paths": list(manifest["files"]), "files": originals, "format": 1}
    info = plistlib.loads(edits[PLIST]["data"])
    info[UNDO_KEY] = lzma.compress(plistlib.dumps(undo, fmt=plistlib.FMT_BINARY), preset=4)
    edits[PLIST]["data"] = plistlib.dumps(info, fmt=plistlib.FMT_BINARY)

    def sign():
        with tempfile.NamedTemporaryFile(suffix=".plist", dir=app.parent) as entitlements:
            entitlements.write(manifest["entitlements"])
            entitlements.flush()
            subprocess.run(
                ["/usr/bin/codesign", "--force", "--sign", "-", "--options", "runtime",
                 "--entitlements", entitlements.name, app],
                check=True,
            )
        verify_signature(app, original=False)
    replace(app, edits, sign)


def read_undo(info):
    encoded = info.get(UNDO_KEY)
    if not isinstance(encoded, bytes):
        raise ValueError("В этой установке нет данных для отката.")
    undo = plistlib.loads(lzma.decompress(encoded))
    paths = undo["paths"]
    files = undo["files"]
    if (undo["format"] != 1 or len(paths) != len(set(paths))
            or not REQUIRED.issubset(files) or not set(files).issubset(paths)
            or not all(allowed_path(path) for path in paths)):
        raise ValueError("Данные для отката повреждены.")
    return undo


def uninstall(app):
    contents = app / "Contents"
    info = plistlib.loads(path_under(contents, PLIST).read_bytes())
    undo = read_undo(info)
    verify_signature(app, original=False)
    files = undo["files"]
    replace(app, {name: files.get(name) for name in undo["paths"]}, lambda: verify_signature(app, original=True))
    updater = contents / UPDATER.rstrip("/")
    if updater.is_dir():
        for directory in sorted(updater.rglob("*"), key=lambda p: len(p.parts), reverse=True):
            if directory.is_dir() and not any(directory.iterdir()):
                directory.rmdir()
        if not any(updater.iterdir()):
            updater.rmdir()


def main(packed=None):
    app = Path(sys.argv[1]).absolute()
    contents = app / "Contents"
    try:
        if app.name != "BetterCmdTab.app" or app.is_symlink() or contents.is_symlink():
            raise ValueError("Выберите установленный BetterCmdTab.app.")
        info = plistlib.loads(path_under(contents, PLIST).read_bytes())
        if info.get("CFBundleIdentifier") != BUNDLE_ID:
            raise ValueError("В выбранном приложении не найден BetterCmdTab.")
        if packed is None:
            uninstall(app)
        else:
            apple_silicon = subprocess.check_output(
                ["/usr/sbin/sysctl", "-n", "hw.optional.arm64"], text=True
            ).strip()
            if apple_silicon != "1":
                raise ValueError("Этот двоичный патч предназначен для Mac с чипом Apple.")
            install(app, packed)
    except (OSError, RuntimeError, ValueError, KeyError, TypeError, struct.error,
            lzma.LZMAError, subprocess.CalledProcessError) as error:
        print(error, file=sys.stderr)
        return 1
    return 0
