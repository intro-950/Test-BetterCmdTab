import base64
import hashlib
import lzma
from pathlib import Path
import plistlib
import struct
import tempfile
import textwrap
import zipfile

from patch_runtime import LITERAL, PLIST, SIGNATURE, TICKET, allowed_path, decode_delta, file_state


ROOT = Path(__file__).resolve().parent
END = "BETTERCMDTAB_PYTHON"


def forward_delta(old, new):
    block_size = 48
    anchors = {old[offset:offset + block_size]: offset for offset in range(0, len(old) - block_size + 1, 24)}
    result = bytearray()
    current = unmatched = 0

    def literal(data):
        if data:
            result.extend(struct.pack("<II", len(data), LITERAL))
            result.extend(data)

    while current + block_size <= len(new):
        reference = anchors.get(new[current:current + block_size])
        if reference is None:
            current += 1
            continue
        length = block_size
        limit = min(len(old) - reference, len(new) - current)
        while length + 256 <= limit and old[reference + length:reference + length + 256] == new[current + length:current + length + 256]:
            length += 256
        while length < limit and old[reference + length] == new[current + length]:
            length += 1
        back = 0
        while current - back > unmatched and reference > back and old[reference - back - 1] == new[current - back - 1]:
            back += 1
        literal(new[unmatched:current - back])
        result.extend(struct.pack("<II", length + back, reference - back))
        current += length
        unmatched = current
    literal(new[unmatched:])
    return bytes(result)


def generate_manifest(before, after, entitlements):
    original = before / "Contents"
    patched = after / "Contents"
    paths = {str(path.relative_to(root)) for root in (original, patched)
             for path in root.rglob("*") if path.is_file() or path.is_symlink()}
    changes = {}
    for name in sorted(paths):
        old = file_state(original / name)
        new = file_state(patched / name)
        if name == SIGNATURE:
            # Signing generates a fresh manifest for the patched executable.
            new = None
        if old == new:
            continue
        if not allowed_path(name):
            raise ValueError(f"Unrecognized changed file: {name}")
        old_bytes = old["data"] if old else b""
        entry = {"before": hashlib.sha256(old_bytes).hexdigest() if old else ""}
        if new:
            new_bytes = new["data"]
            delta = forward_delta(old_bytes, new_bytes)
            if decode_delta(old_bytes, delta, len(new_bytes)) != new_bytes:
                raise ValueError(f"Patch round trip failed for {name}")
            entry.update(delta=delta, size=len(new_bytes), mode=new["mode"])
        changes[name] = entry
    if PLIST not in changes or SIGNATURE not in changes or TICKET not in changes:
        raise ValueError("Missing metadata needed for exact restoration")
    data = plistlib.dumps({"files": changes, "entitlements": entitlements.read_bytes()}, fmt=plistlib.FMT_BINARY)
    return base64.b85encode(lzma.compress(data, preset=4)).decode("ascii")


def command(packed):
    launcher = (ROOT / "launcher.sh").read_text()
    runtime = (ROOT / "patch_runtime.py").read_text()
    if packed is None:
        invocation = "sys.exit(main())"
        prefs = "remove_swipe_preset"
        success = "Патч удалён. Исходные файлы и подпись BetterCmdTab восстановлены."
    else:
        invocation = 'sys.exit(main("""\n' + "\n".join(textwrap.wrap(packed, width=100)) + '\n"""))'
        prefs = "apply_presets"
        success = "Патч установлен. Данные для отката записаны в BetterCmdTab.app."
    return (
        launcher + "\n" + (ROOT / "preferences.sh").read_text() + "\n"
        + 'picker=no\nconfigure=yes\n'
        + 'if [[ ${1:-} == --files-only ]]; then shift; configure=no; fi\n'
        + 'select_target "$@"\nwait_until_closed\n'
        + f'/usr/bin/python3 - "$target" <<\'{END}\'\n{runtime}\n{invocation}\n{END}\n'
        + f'printf \'%s\\n\' \'{success}\'\n'
        + f'if [[ $configure == yes ]]; then {prefs} "$bundle_id"; fi\n'
        + 'if [[ $picker == yes ]]; then /usr/bin/open "$target"; fi\n'
    )


def make_archive(before, after, entitlements, output):
    packed = generate_manifest(before, after, entitlements)
    with tempfile.TemporaryDirectory(prefix="bettercmdtab-command-files-") as directory:
        with zipfile.ZipFile(output, "w", compression=zipfile.ZIP_DEFLATED) as archive:
            for name, data in (("Инсталлятор.command", packed), ("Деинсталлятор.command", None)):
                script = Path(directory) / name
                script.write_text(command(data), encoding="utf-8")
                script.chmod(0o755)
                archive.write(script, name)
            archive.write(ROOT / "Readme.txt", "Readme.txt")
