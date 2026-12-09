#!/usr/bin/env python3
import concurrent.futures
import difflib
import hashlib
import json
import mimetypes
import os
import shutil
import stat
import subprocess
import sys
import tarfile
import threading
import time
import zipfile
from pathlib import Path
from urllib.parse import unquote

HOME = Path.home()
CONFIG_DIR = HOME / ".config" / "shell27"
META_PATH = CONFIG_DIR / "finder-meta.json"
SIDEBAR_PATH = CONFIG_DIR / "finder-sidebar.json"
CONFIG_PATH = CONFIG_DIR / "finder-config.json"
# Short-lived session state shared by all Finder windows, not a preference.
RUNTIME_DIR = Path(os.environ.get("XDG_RUNTIME_DIR") or (HOME / ".cache" / "shell27"))
CLIPBOARD_PATH = RUNTIME_DIR / "shell27-finder-clipboard.json"
OPERATIONS_PATH = RUNTIME_DIR / "shell27-finder-ops.json"
THUMB_DIR = HOME / ".cache" / "shell27" / "finder-thumbs"
TRASH_FILES = HOME / ".local" / "share" / "Trash" / "files"
TRASH_INFO = HOME / ".local" / "share" / "Trash" / "info"

CONFIG_DIR.mkdir(parents=True, exist_ok=True)
THUMB_DIR.mkdir(parents=True, exist_ok=True)

OUT_LOCK = threading.Lock()
META_LOCK = threading.RLock()
SIDEBAR_LOCK = threading.RLock()
CONFIG_LOCK = threading.RLock()
OPS_LOCK = threading.RLock()
LOCAL_OPS = {}
THUMB_POOL = concurrent.futures.ThreadPoolExecutor(max_workers=4)
THUMB_INFLIGHT = set()
PENDING_PASTES = {}
UNDO_STACK = []
REDO_STACK = []


def _pid_alive(pid: int) -> bool:
    if not pid or pid <= 0:
        return False
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return False


def _read_ops_map() -> dict:
    with OPS_LOCK:
        try:
            raw = json.loads(OPERATIONS_PATH.read_text(encoding="utf-8"))
            if not isinstance(raw, dict):
                raw = {}
        except (FileNotFoundError, json.JSONDecodeError, OSError):
            raw = {}
        now = time.time()
        cleaned = {}
        changed = False
        for k, v in raw.items():
            if not isinstance(v, dict):
                changed = True
                continue
            pid = int(v.get("pid", 0) or 0)
            upd = float(v.get("updatedAt", 0) or 0)
            if not _pid_alive(pid) or (now - upd > 3600):
                changed = True
                continue
            cleaned[k] = v
        if changed:
            _write_ops_map(cleaned)
        return cleaned


def _write_ops_map(ops_map: dict):
    with OPS_LOCK:
        try:
            OPERATIONS_PATH.parent.mkdir(parents=True, exist_ok=True)
            tmp = OPERATIONS_PATH.with_name(OPERATIONS_PATH.name + ".tmp")
            tmp.write_text(json.dumps(ops_map), encoding="utf-8")
            tmp.replace(OPERATIONS_PATH)
        except Exception:
            pass


def _emit_ops_state(ops_map=None):
    if ops_map is None:
        ops_map = _read_ops_map()
    ops_list = sorted(ops_map.values(), key=lambda x: float(x.get("startedAt", 0) or 0))
    emit({"event": "opsState", "ops": ops_list})


class OpContext:
    """Tracks a background file operation across Finder windows with pause/cancel."""

    def __init__(self, kind: str, label: str, total_bytes: int = 0, total_items: int = 0,
                 pausable: bool = True, cancellable: bool = True, dest: str = ""):
        self.op_id = f"{os.getpid()}-{time.time_ns()}-{threading.get_ident()}"
        self.kind = kind
        self.label = label
        self.dest = str(dest or "")
        self.total_bytes = max(0, int(total_bytes))
        self.total_items = max(0, int(total_items))
        self.done_bytes = 0
        self.done_items = 0
        self.detail = ""
        self.progress = 0.0 if (total_bytes > 0 or total_items > 0) else -1.0
        self.pausable = pausable
        self.cancellable = cancellable
        self.paused = False
        self.cancelled = False
        self.started_at = time.time()
        self._last_flush = 0.0
        self._last_speed_t = time.monotonic()
        self._last_speed_b = 0
        self.speed_bps = 0.0
        self.eta_sec = -1
        self._proc = None
        self._finished = False

    def _to_dict(self) -> dict:
        return {
            "opId": self.op_id,
            "pid": os.getpid(),
            "kind": self.kind,
            "label": self.label,
            "dest": self.dest,
            "detail": self.detail,
            "progress": self.progress,
            "doneBytes": self.done_bytes,
            "totalBytes": self.total_bytes,
            "doneItems": self.done_items,
            "totalItems": self.total_items,
            "speedBps": int(self.speed_bps),
            "etaSec": int(self.eta_sec),
            "pausable": self.pausable,
            "cancellable": self.cancellable,
            "paused": self.paused,
            "cancelled": self.cancelled,
            "startedAt": self.started_at,
            "updatedAt": time.time(),
        }

    def start(self):
        with OPS_LOCK:
            LOCAL_OPS[self.op_id] = self
            ops_map = _read_ops_map()
            ops_map[self.op_id] = self._to_dict()
            _write_ops_map(ops_map)
        _emit_ops_state(ops_map)

    def sync_flags(self):
        ops_map = _read_ops_map()
        remote = ops_map.get(self.op_id)
        if remote:
            if remote.get("cancelled"):
                self.cancelled = True
                self.paused = False
            elif self.pausable:
                self.paused = bool(remote.get("paused", False))

    def wait_if_paused_or_cancelled(self) -> bool:
        self.sync_flags()
        while self.paused and not self.cancelled:
            time.sleep(0.12)
            self.sync_flags()
        if self.cancelled and self._proc is not None:
            try:
                self._proc.terminate()
            except Exception:
                pass
        return self.cancelled

    def update(self, done_bytes=None, done_items=None, detail=None, progress=None, label=None, force=False):
        if done_bytes is not None:
            self.done_bytes = max(0, int(done_bytes))
        if done_items is not None:
            self.done_items = max(0, int(done_items))
        if detail is not None:
            self.detail = str(detail)
        if label is not None:
            self.label = str(label)
        if progress is not None:
            self.progress = float(progress)
        elif self.total_bytes > 0:
            self.progress = min(1.0, self.done_bytes / self.total_bytes)
        elif self.total_items > 0:
            self.progress = min(1.0, self.done_items / self.total_items)
        now = time.monotonic()
        if not force and (now - self._last_flush) < 0.12:
            return
        dt = now - self._last_speed_t
        if dt >= 0.35 and self.total_bytes > 0 and not self.paused:
            db = self.done_bytes - self._last_speed_b
            inst_speed = max(0.0, db / dt)
            self.speed_bps = inst_speed if self.speed_bps <= 0 else (0.65 * self.speed_bps + 0.35 * inst_speed)
            self._last_speed_t = now
            self._last_speed_b = self.done_bytes
            rem = max(0, self.total_bytes - self.done_bytes)
            self.eta_sec = int(rem / self.speed_bps) if self.speed_bps > 1024 else -1
        elif self.paused:
            self._last_speed_t = now
            self._last_speed_b = self.done_bytes
        self._last_flush = now
        with OPS_LOCK:
            if self._finished:
                return
            ops_map = _read_ops_map()
            ops_map[self.op_id] = self._to_dict()
            _write_ops_map(ops_map)
        _emit_ops_state(ops_map)

    def finish(self):
        with OPS_LOCK:
            self._finished = True
            LOCAL_OPS.pop(self.op_id, None)
            ops_map = _read_ops_map()
            ops_map.pop(self.op_id, None)
            _write_ops_map(ops_map)
        _emit_ops_state(ops_map)


def handle_ops_get(cmd):
    _emit_ops_state()


def handle_op_pause(cmd):
    op_id = str(cmd.get("opId", ""))
    paused = bool(cmd.get("paused", True))
    with OPS_LOCK:
        local = LOCAL_OPS.get(op_id)
        if local and local.pausable:
            local.paused = paused
        ops_map = _read_ops_map()
        if op_id in ops_map and ops_map[op_id].get("pausable", True):
            ops_map[op_id]["paused"] = paused
            ops_map[op_id]["updatedAt"] = time.time()
            _write_ops_map(ops_map)
    _emit_ops_state(ops_map)


def handle_op_cancel(cmd):
    op_id = str(cmd.get("opId", ""))
    with OPS_LOCK:
        local = LOCAL_OPS.get(op_id)
        if local:
            local.cancelled = True
            local.paused = False
            if local._proc is not None:
                try:
                    local._proc.terminate()
                except Exception:
                    pass
        ops_map = _read_ops_map()
        if op_id in ops_map:
            ops_map[op_id]["cancelled"] = True
            ops_map[op_id]["paused"] = False
            ops_map[op_id]["updatedAt"] = time.time()
            _write_ops_map(ops_map)
    _emit_ops_state(ops_map)


def _push_undo(entry):
    UNDO_STACK.append(entry)
    if len(UNDO_STACK) > 50:
        del UNDO_STACK[:-50]
    REDO_STACK.clear()


def _migrate_meta_path(old_p, new_p):
    meta = load_meta()
    changed = False
    if str(old_p) in meta.get("tags", {}):
        meta["tags"][str(new_p)] = meta["tags"].pop(str(old_p))
        changed = True
    if str(old_p) in meta.get("folderColors", {}):
        meta["folderColors"][str(new_p)] = meta["folderColors"].pop(str(old_p))
        changed = True
    if changed:
        save_meta(meta)

IMAGE_EXTS = {".png", ".jpg", ".jpeg", ".webp", ".gif", ".bmp", ".svg", ".ico", ".avif"}
AUDIO_EXTS = {".mp3", ".wav", ".flac", ".ogg", ".opus", ".m4a", ".aac", ".wma", ".aiff"}
VIDEO_EXTS = {".mp4", ".mov", ".mkv", ".webm", ".avi", ".m4v"}
DOC_EXTS = {
    ".docx", ".doc", ".odt", ".rtf", ".xlsx", ".xls", ".ods",
    ".pptx", ".ppt", ".odp", ".txt", ".md", ".csv", ".html"
}
TEXT_EXTS = {
    ".txt", ".md", ".markdown", ".json", ".qml", ".js", ".ts", ".py", ".sh",
    ".rs", ".c", ".cpp", ".h", ".hpp", ".css", ".html", ".xml", ".yaml", ".yml",
    ".toml", ".ini", ".conf", ".log", ".csv", ".desktop"
}

TAG_DEFS = [
    {"name": "Red", "color": "#FF3B30"},
    {"name": "Orange", "color": "#FF9500"},
    {"name": "Yellow", "color": "#FFCC00"},
    {"name": "Green", "color": "#28CD41"},
    {"name": "Blue", "color": "#007AFF"},
    {"name": "Purple", "color": "#AF52DE"},
    {"name": "Gray", "color": "#8E8E93"},
]

KIND_LABELS = {
    ".md": "Markdown Document",
    ".txt": "Plain Text Document",
    ".pdf": "PDF Document",
    ".docx": "Word Document",
    ".doc": "Word Document",
    ".xlsx": "Excel Spreadsheet",
    ".csv": "CSV Spreadsheet",
    ".pptx": "PowerPoint Presentation",
    ".pages": "Pages Document",
    ".zip": "ZIP Archive",
    ".tar": "TAR Archive",
    ".gz": "GZip Archive",
    ".xz": "XZ Archive",
    ".7z": "7-Zip Archive",
    ".py": "Python Script",
    ".qml": "QML Source",
    ".js": "JavaScript File",
    ".json": "JSON Document",
    ".sh": "Shell Script",
    ".png": "PNG Image",
    ".jpg": "JPEG Image",
    ".jpeg": "JPEG Image",
    ".webp": "WebP Image",
    ".gif": "GIF Image",
    ".svg": "SVG Image",
    ".mp4": "MPEG-4 Movie",
    ".mov": "QuickTime Movie",
    ".mkv": "Matroska Video",
    ".mp3": "MP3 Audio",
    ".wav": "Waveform Audio",
    ".flac": "FLAC Audio",
    ".desktop": "Application",
    ".appimage": "AppImage Application",
}


def emit(obj):
    line = json.dumps(obj, ensure_ascii=False)
    with OUT_LOCK:
        sys.stdout.write(line + "\n")
        sys.stdout.flush()


def load_meta():
    with META_LOCK:
        if META_PATH.exists():
            try:
                return json.loads(META_PATH.read_text(encoding="utf-8"))
            except Exception:
                pass
        return {"tags": {}, "folderColors": {}}


def save_meta(meta):
    with META_LOCK:
        tmp = META_PATH.with_suffix(".tmp")
        tmp.write_text(json.dumps(meta, indent=2, ensure_ascii=False), encoding="utf-8")
        tmp.replace(META_PATH)


def record_recent(path_str: str, meta=None):
    """Record a recently visited directory or opened item in finder-meta.json."""
    if not path_str or path_str.startswith("finder://"):
        return
    try:
        p = Path(path_str).expanduser()
        if not p.exists():
            return
        norm = str(p)
        if str(TRASH_FILES) and norm.startswith(str(TRASH_FILES)):
            return
    except OSError:
        return
    if meta is None:
        meta = load_meta()
    recents = meta.get("recents", [])
    if not isinstance(recents, list):
        recents = []
    filtered = []
    for entry in recents:
        ep = entry.get("path", "") if isinstance(entry, dict) else str(entry)
        if ep and ep != norm:
            filtered.append(entry)
    filtered.insert(0, {"path": norm, "ts": int(time.time() * 1000)})
    meta["recents"] = filtered[:60]
    save_meta(meta)


def read_tags(path_str, meta):
    tags = []
    try:
        raw = os.getxattr(path_str, "user.xdg.tags")
        tags = [t.strip() for t in raw.decode("utf-8", errors="ignore").split(",") if t.strip()]
    except Exception:
        pass
    if not tags:
        tags = list(meta.get("tags", {}).get(path_str, []))
    return tags


def write_tags(path_str, tags):
    clean = []
    for t in tags:
        if t and t not in clean:
            clean.append(t)
    try:
        if clean:
            os.setxattr(path_str, "user.xdg.tags", ",".join(clean).encode("utf-8"))
        else:
            try:
                os.removexattr(path_str, "user.xdg.tags")
            except OSError:
                pass
    except Exception:
        pass
    meta = load_meta()
    if clean:
        meta.setdefault("tags", {})[path_str] = clean
    else:
        meta.get("tags", {}).pop(path_str, None)
    save_meta(meta)
    return clean


ICON_CACHE = HOME / ".cache" / "shell27" / "icon-index.json"

class IconResolver:
    def __init__(self):
        self.theme_dark = True
        self.index = {"dark": {}, "light": {}}
        if not self._load_cache():
            self._build_index()
            self._save_cache()

    def _load_cache(self):
        if ICON_CACHE.exists():
            try:
                data = json.loads(ICON_CACHE.read_text(encoding="utf-8"))
                if "dark" in data and "light" in data and len(data["dark"]) > 0:
                    self.index = data
                    return True
            except Exception:
                pass
        return False

    def _save_cache(self):
        try:
            ICON_CACHE.parent.mkdir(parents=True, exist_ok=True)
            ICON_CACHE.write_text(json.dumps(self.index, ensure_ascii=False), encoding="utf-8")
        except Exception:
            pass

    def _theme_roots(self, dark):
        if dark:
            names = ["MacOS-Like-Dark", "MacTahoe-dark", "MacTahoe", "Papirus-Dark", "Papirus", "hicolor"]
        else:
            names = ["MacOS-Like-Light", "MacTahoe-light", "MacTahoe", "Papirus-Light", "Papirus", "hicolor"]
        bases = [HOME / ".local" / "share" / "icons", Path("/usr/share/icons")]
        roots = []
        for n in names:
            for b in bases:
                p = b / n
                if p.is_dir():
                    roots.append(p)
        return roots

    def _build_index(self):
        preferred_sizes = ["128", "scalable", "64", "96", "48", "32", "256", "128x128", "64x64", "48x48", "32x32", "256x256"]
        for mode, dark in [("dark", True), ("light", False)]:
            table = {}
            for root in reversed(self._theme_roots(dark)):
                for dirpath, _, filenames in os.walk(root):
                    dp = Path(dirpath)
                    if "symbolic" in dp.parts:
                        continue
                    score = 1
                    for i, s in enumerate(preferred_sizes):
                        if s in dp.parts:
                            score = 100 - i
                            break
                    for fn in filenames:
                        if not fn.endswith((".svg", ".png")):
                            continue
                        stem = os.path.splitext(fn)[0]
                        if fn.endswith(".svg"):
                            score_f = score + 5
                        else:
                            score_f = score
                        prev = table.get(stem)
                        if prev is None or score_f >= prev[0]:
                            table[stem] = (score_f, str(dp / fn))
            self.index[mode] = {k: v[1] for k, v in table.items()}

    def lookup(self, names, dark=True):
        table = self.index["dark" if dark else "light"]
        for name in names:
            if not name:
                continue
            if os.path.isabs(name) and os.path.exists(name):
                return name
            if name in table:
                return table[name]
        # Fallback cross-mode
        other = self.index["light" if dark else "dark"]
        for name in names:
            if name and name in other:
                return other[name]
        return ""


ICONS = IconResolver()


def parse_desktop(path: Path):
    name = path.stem
    icon = ""
    no_display = False
    try:
        in_entry = False
        for line in path.read_text(encoding="utf-8", errors="ignore").splitlines():
            s = line.strip()
            if s.startswith("["):
                in_entry = (s == "[Desktop Entry]")
                continue
            if not in_entry or "=" not in s:
                continue
            k, v = s.split("=", 1)
            k = k.strip()
            v = v.strip()
            if k == "Name" and name == path.stem:
                name = v
            elif k == "Icon":
                icon = v
            elif k == "NoDisplay" and v.lower() == "true":
                no_display = True
    except Exception:
        pass
    return name, icon, no_display


def resolve_item_icon(path: Path, is_dir: bool, dark: bool, desktop_icon: str = ""):
    if is_dir:
        special = {
            str(HOME): ["folder-home", "user-home", "folder"],
            str(HOME / "Desktop"): ["folder-desktop", "user-desktop", "folder"],
            str(HOME / "Documents"): ["folder-documents", "folder-text", "folder"],
            str(HOME / "Downloads"): ["folder-downloads", "folder-download", "folder"],
            str(HOME / "Pictures"): ["folder-pictures", "folder-images", "folder"],
            str(HOME / "Music"): ["folder-music", "folder-sound", "folder"],
            str(HOME / "Videos"): ["folder-videos", "folder-video", "folder"],
            str(HOME / "Public"): ["folder-publicshare", "folder-network", "folder"],
            str(HOME / "Applications"): ["folder-activities", "folder-applications", "folder"],
            str(HOME / "iCloud Drive"): ["folder-cloud", "folder-sync", "folder"],
        }
        names = special.get(str(path), ["folder", "inode-directory"])
        return ICONS.lookup(names, dark)

    ext = path.suffix.lower()
    if ext == ".desktop" and desktop_icon:
        res = ICONS.lookup([desktop_icon, "application-x-executable"], dark)
        if res:
            return res

    mime, _ = mimetypes.guess_type(str(path))
    candidates = []
    if mime:
        candidates.append(mime.replace("/", "-"))
    ext_map = {
        ".md": ["text-markdown", "text-x-markdown", "text-x-generic"],
        ".markdown": ["text-markdown", "text-x-generic"],
        ".pdf": ["application-pdf", "x-office-document"],
        ".docx": ["application-vnd.openxmlformats-officedocument.wordprocessingml.document", "x-office-document", "application-msword"],
        ".doc": ["application-msword", "x-office-document"],
        ".xlsx": ["application-vnd.openxmlformats-officedocument.spreadsheetml.sheet", "x-office-spreadsheet"],
        ".csv": ["text-csv", "x-office-spreadsheet"],
        ".pptx": ["application-vnd.openxmlformats-officedocument.presentationml.presentation", "x-office-presentation"],
        ".zip": ["application-zip", "package-x-generic"],
        ".tar": ["application-x-tar", "package-x-generic"],
        ".gz": ["application-gzip", "package-x-generic"],
        ".xz": ["application-x-xz", "package-x-generic"],
        ".7z": ["application-x-7z-compressed", "package-x-generic"],
        ".py": ["text-x-python", "text-x-script"],
        ".qml": ["text-x-qml", "text-x-script", "text-x-c++src"],
        ".js": ["application-javascript", "text-javascript", "text-x-script"],
        ".json": ["application-json", "text-x-script"],
        ".sh": ["application-x-shellscript", "text-x-script"],
        ".html": ["text-html"],
        ".css": ["text-css"],
        ".mp3": ["audio-mpeg", "audio-x-generic"],
        ".wav": ["audio-x-wav", "audio-x-generic"],
        ".flac": ["audio-flac", "audio-x-generic"],
        ".mp4": ["video-mp4", "video-x-generic"],
        ".mov": ["video-quicktime", "video-x-generic"],
        ".mkv": ["video-x-matroska", "video-x-generic"],
        ".png": ["image-png", "image-x-generic"],
        ".jpg": ["image-jpeg", "image-x-generic"],
        ".jpeg": ["image-jpeg", "image-x-generic"],
        ".webp": ["image-webp", "image-x-generic"],
        ".svg": ["image-svg+xml", "image-x-generic"],
        ".appimage": ["application-x-executable"],
    }
    candidates.extend(ext_map.get(ext, []))
    if mime and mime.startswith("text/"):
        candidates.append("text-plain")
    elif mime and mime.startswith("image/"):
        candidates.append("image-x-generic")
    elif mime and mime.startswith("video/"):
        candidates.append("video-x-generic")
    elif mime and mime.startswith("audio/"):
        candidates.append("audio-x-generic")
    candidates.extend(["text-x-generic", "application-octet-stream", "unknown"])
    return ICONS.lookup(candidates, dark)


def thumb_cache_path(path_str: str, mtime: float):
    key = hashlib.sha1(f"{path_str}:{int(mtime)}".encode("utf-8")).hexdigest()
    return THUMB_DIR / f"{key}.png"


def make_thumbnail(path_str: str, mtime: float):
    out = thumb_cache_path(path_str, mtime)
    if out.exists():
        return str(out)
    ext = Path(path_str).suffix.lower()
    if ext == ".svg":
        return path_str
    try:
        if ext in IMAGE_EXTS:
            try:
                from PIL import Image, ImageOps
                with Image.open(path_str) as im:
                    im = ImageOps.exif_transpose(im)
                    im.thumbnail((256, 256))
                    im.save(out, "PNG")
                return str(out)
            except Exception:
                return path_str
        elif ext in VIDEO_EXTS and shutil.which("ffmpegthumbnailer"):
            subprocess.run(
                ["ffmpegthumbnailer", "-i", path_str, "-o", str(out), "-s", "256"],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=4
            )
            if out.exists():
                return str(out)
        elif ext == ".pdf" and shutil.which("pdftoppm"):
            prefix = str(out.with_suffix(""))
            subprocess.run(
                ["pdftoppm", "-png", "-f", "1", "-l", "1", "-scale-to", "256", path_str, prefix],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=4
            )
            for cand in [Path(prefix + "-1.png"), Path(prefix + "-01.png")]:
                if cand.exists():
                    cand.replace(out)
                    return str(out)
    except Exception:
        pass
    return ""


def schedule_thumb(path_str: str, mtime: float, req_id: str):
    if path_str in THUMB_INFLIGHT:
        return
    THUMB_INFLIGHT.add(path_str)

    def task():
        try:
            tp = make_thumbnail(path_str, mtime)
            if tp:
                emit({"event": "thumb", "reqId": req_id, "path": path_str, "thumb": tp})
        finally:
            THUMB_INFLIGHT.discard(path_str)

    THUMB_POOL.submit(task)


def format_size(n: int):
    if n < 1024:
        return f"{n} bytes"
    for unit in ["KB", "MB", "GB", "TB"]:
        n /= 1024.0
        if n < 1024.0 or unit == "TB":
            return f"{n:.1f} {unit}" if n < 10 else f"{n:.0f} {unit}"
    return "0 bytes"


def kind_for(path: Path, is_dir: bool):
    if is_dir:
        return "Folder"
    ext = path.suffix.lower()
    if ext in KIND_LABELS:
        return KIND_LABELS[ext]
    mime, _ = mimetypes.guess_type(str(path))
    if mime:
        if mime.startswith("image/"):
            return f"{ext.lstrip('.').upper()} Image" if ext else "Image"
        if mime.startswith("text/"):
            return "Text Document"
    return f"{ext.lstrip('.').upper()} File" if ext else "Document"


def build_entry(p: Path, meta: dict, dark: bool, req_id: str, display_override: str = "", icon_override: str = ""):
    path_str = str(p)
    try:
        st = p.lstat()
        is_link = stat.S_ISLNK(st.st_mode)
        if is_link:
            try:
                st = p.stat()
            except OSError:
                pass
        is_dir = stat.S_ISDIR(st.st_mode)
        size = 0 if is_dir else st.st_size
        mtime = st.st_mtime
        ctime = st.st_ctime
    except OSError:
        is_dir = p.is_dir()
        is_link = p.is_symlink()
        size = 0
        mtime = 0
        ctime = 0

    ext = p.suffix.lower()
    display_name = display_override or p.name
    desktop_icon = icon_override
    if not is_dir and ext == ".desktop" and not desktop_icon:
        dname, dicon, _ = parse_desktop(p)
        display_name = display_override or dname
        desktop_icon = dicon

    icon_path = resolve_item_icon(p, is_dir, dark, desktop_icon)
    thumb_path = ""
    if not is_dir and (ext in IMAGE_EXTS or ext in VIDEO_EXTS or ext == ".pdf"):
        cached = thumb_cache_path(path_str, mtime)
        if cached.exists():
            thumb_path = str(cached)
        elif ext in IMAGE_EXTS:
            thumb_path = path_str
            schedule_thumb(path_str, mtime, req_id)
        else:
            schedule_thumb(path_str, mtime, req_id)

    child_count = -1
    if is_dir:
        try:
            with os.scandir(path_str) as it:
                child_count = sum(1 for _ in it)
        except OSError:
            child_count = 0

    tags = read_tags(path_str, meta)
    folder_color = meta.get("folderColors", {}).get(path_str, "") if is_dir else ""

    return {
        "name": p.name,
        "displayName": display_name,
        "path": path_str,
        "isDir": is_dir,
        "isLink": is_link,
        "isImage": ext in IMAGE_EXTS,
        "isVideo": ext in VIDEO_EXTS,
        "isText": ext in TEXT_EXTS,
        "isPdf": ext == ".pdf",
        "isDesktop": ext == ".desktop",
        "ext": ext,
        "size": size,
        "sizeText": f"{child_count} items" if is_dir and child_count >= 0 else ("--" if is_dir else format_size(size)),
        "mtime": int(mtime * 1000),
        "ctime": int(ctime * 1000),
        "kind": kind_for(p, is_dir),
        "icon": icon_path,
        "thumb": thumb_path,
        "tags": tags,
        "folderColor": folder_color,
        "childCount": child_count,
    }


def list_virtual(kind: str, show_hidden: bool, dark: bool, req_id: str, tag_filter: str = ""):
    meta = load_meta()
    items = []
    if kind == "recents":
        seen = set()
        for entry in meta.get("recents", []):
            ps = entry.get("path", "") if isinstance(entry, dict) else str(entry)
            if not ps or ps in seen:
                continue
            seen.add(ps)
            fp = Path(ps)
            if not fp.exists():
                continue
            if not show_hidden and fp.name.startswith("."):
                continue
            items.append(build_entry(fp, meta, dark, req_id))
    elif kind == "applications":
        seen = set()
        app_dirs = [HOME / "Applications", HOME / ".local" / "share" / "applications", Path("/usr/share/applications")]
        for d in app_dirs:
            if not d.is_dir():
                continue
            try:
                for p in sorted(d.iterdir(), key=lambda x: x.name.lower()):
                    if p.suffix.lower() == ".desktop":
                        dname, dicon, no_disp = parse_desktop(p)
                        if no_disp:
                            continue
                        if dname.lower() in seen:
                            continue
                        seen.add(dname.lower())
                        items.append(build_entry(p, meta, dark, req_id, dname, dicon))
                    elif d == HOME / "Applications":
                        items.append(build_entry(p, meta, dark, req_id))
            except OSError:
                pass
        items.sort(key=lambda x: x["displayName"].lower())
    elif kind == "home":
        if HOME.is_dir():
            for p in sorted(HOME.iterdir(), key=lambda x: x.name.lower()):
                if not show_hidden and p.name.startswith("."):
                    continue
                items.append(build_entry(p, meta, dark, req_id))
    elif kind == "trash":
        if TRASH_FILES.is_dir():
            for p in TRASH_FILES.iterdir():
                items.append(build_entry(p, meta, dark, req_id))
    elif kind == "tag":
        all_tagged = set(meta.get("tags", {}).keys())
        for path_str in all_tagged:
            p = Path(path_str)
            if not p.exists():
                continue
            tags = read_tags(path_str, meta)
            if not tag_filter or tag_filter == "All" or tag_filter in tags:
                items.append(build_entry(p, meta, dark, req_id))
    elif kind == "network":
        gvfs = Path(f"/run/user/{os.getuid()}/gvfs")
        if gvfs.is_dir():
            for p in gvfs.iterdir():
                items.append(build_entry(p, meta, dark, req_id))
    return items


def sort_items(items, sort_by: str, sort_asc: bool):
    def key_fn(it):
        folder_rank = 0 if it["isDir"] else 1
        if sort_by == "date":
            val = it["mtime"]
        elif sort_by == "size":
            val = it["size"]
        elif sort_by == "kind":
            val = it["kind"].lower()
        elif sort_by == "tag":
            val = (it["tags"][0].lower() if it["tags"] else "zzz")
        else:
            val = it["displayName"].lower()
        return val

    if sort_by == "name":
        dirs = sorted([i for i in items if i["isDir"]], key=lambda x: x["displayName"].lower(), reverse=not sort_asc)
        files = sorted([i for i in items if not i["isDir"]], key=lambda x: x["displayName"].lower(), reverse=not sort_asc)
        return dirs + files
    return sorted(items, key=key_fn, reverse=not sort_asc)


def handle_list(cmd):
    req_id = cmd.get("reqId", "")
    path = cmd.get("path", str(HOME))
    show_hidden = bool(cmd.get("showHidden", False))
    dark = bool(cmd.get("dark", True))
    sort_by = cmd.get("sortBy", "name")
    sort_asc = bool(cmd.get("sortAsc", True))
    query = str(cmd.get("search", "")).strip().lower()

    meta = load_meta()
    virtual_prefix = "finder://"
    disk_free = ""
    items = []

    if path.startswith(virtual_prefix):
        v = path[len(virtual_prefix):]
        if v.startswith("tag/"):
            items = list_virtual("tag", show_hidden, dark, req_id, unquote(v[4:]))
        else:
            items = list_virtual(v, show_hidden, dark, req_id)
        try:
            du = shutil.disk_usage(HOME)
            disk_free = f"{du.free / (1024**3):.2f} GB available"
        except Exception:
            pass
    else:
        target = Path(path).expanduser()
        if not target.exists() and path == str(HOME / "iCloud Drive"):
            target.mkdir(parents=True, exist_ok=True)
        if target.is_dir():
            if req_id.startswith("list-") and not query and not str(target).startswith(str(TRASH_FILES)):
                record_recent(str(target), meta)
            try:
                with os.scandir(target) as it:
                    for entry in it:
                        if not show_hidden and entry.name.startswith("."):
                            continue
                        items.append(build_entry(Path(entry.path), meta, dark, req_id))
            except PermissionError:
                emit({"event": "error", "reqId": req_id, "message": "Permission denied"})
            try:
                du = shutil.disk_usage(target)
                disk_free = f"{du.free / (1024**3):.2f} GB available"
            except Exception:
                pass

    if query:
        search_root = target if (not path.startswith(virtual_prefix) and target.is_dir()) else HOME
        matched = []
        max_results = 300

        def do_search(s_dir):
            try:
                for root_dir, dirs, files in os.walk(str(s_dir), followlinks=False):
                    if not show_hidden:
                        dirs[:] = [d for d in dirs if not d.startswith(".") and d not in ("node_modules", "__pycache__", ".git", ".cache", ".local", ".cargo")]
                    else:
                        dirs[:] = [d for d in dirs if d not in ("node_modules", "__pycache__", ".git", ".cache", ".cargo")]

                    try:
                        rel = os.path.relpath(root_dir, str(s_dir))
                        if rel != "." and rel.count(os.sep) > 6:
                            dirs[:] = []
                            continue
                    except Exception:
                        pass

                    for d in dirs:
                        if query in d.lower():
                            dp = Path(root_dir) / d
                            matched.append(build_entry(dp, meta, dark, req_id))
                            if len(matched) >= max_results:
                                return

                    for f in files:
                        if not show_hidden and f.startswith("."):
                            continue
                        if query in f.lower():
                            fp = Path(root_dir) / f
                            matched.append(build_entry(fp, meta, dark, req_id))
                            if len(matched) >= max_results:
                                return
            except Exception:
                pass

        do_search(search_root)

        # Fallback to HOME search if 0 results in search_root and search_root != HOME
        if len(matched) == 0 and search_root != HOME:
            do_search(HOME)

        # Tag matches
        for path_str, tag_list in meta.get("tags", {}).items():
            if any(query in t.lower() for t in tag_list):
                tp = Path(path_str)
                if tp.exists() and all(it["path"] != path_str for it in matched):
                    matched.append(build_entry(tp, meta, dark, req_id))
                    if len(matched) >= max_results:
                        break

        items = matched

    items = sort_items(items, sort_by, sort_asc) if not (path == "finder://recents" and not query and sort_by == "name") else items
    stamp = ""
    dir_icon = ""
    if not path.startswith(virtual_prefix) and not query and target.is_dir():
        stamp = _dir_stamp(target, show_hidden)
        dir_icon = resolve_item_icon(target, True, dark)
    emit({
        "event": "listed",
        "reqId": req_id,
        "path": path,
        "items": items,
        "diskFree": disk_free,
        "count": len(items),
        "stamp": stamp,
        "dirIcon": dir_icon,
    })


def _dir_stamp(target: Path, show_hidden: bool) -> str:
    """Fast directory fingerprint for live reload without full UI rebuild."""
    try:
        st = target.stat()
        count = 0
        max_mt = st.st_mtime_ns
        total_sz = 0
        name_hash = 0
        with os.scandir(target) as it:
            for entry in it:
                if not show_hidden and entry.name.startswith("."):
                    continue
                count += 1
                name_hash ^= hash(entry.name)
                try:
                    est = entry.stat(follow_symlinks=False)
                    if est.st_mtime_ns > max_mt:
                        max_mt = est.st_mtime_ns
                    total_sz += est.st_size
                except OSError:
                    pass
        return f"{st.st_mtime_ns}:{count}:{max_mt}:{total_sz}:{name_hash & 0xFFFFFFFF}"
    except OSError:
        return ""


def handle_check_dir(cmd):
    path = cmd.get("path", "")
    if not path or path.startswith("finder://"):
        return
    show_hidden = bool(cmd.get("showHidden", False))
    known_stamp = str(cmd.get("knownStamp", ""))
    target = Path(path).expanduser()
    if not target.is_dir():
        return
    stamp = _dir_stamp(target, show_hidden)
    if stamp and stamp != known_stamp:
        emit({"event": "dirChanged", "path": path, "stamp": stamp})


def _decode_udev_escape(s: str) -> str:
    """Decode \\xHH escapes used in /dev/disk/by-label and /etc/fstab."""
    import re
    return re.sub(r"\\x([0-9a-fA-F]{2})", lambda m: chr(int(m.group(1), 16)), s)


def _get_mount_labels():
    """Get user-friendly labels for mounted volumes from fstab, by-label, and lsblk."""
    labels = {}

    # 1. /etc/fstab x-gvfs-name=... (written by gnome-disks for custom display names)
    try:
        fstab = Path("/etc/fstab")
        if fstab.is_file():
            for line in fstab.read_text(encoding="utf-8", errors="ignore").splitlines():
                s = line.strip()
                if not s or s.startswith("#"):
                    continue
                parts = s.split()
                if len(parts) < 4:
                    continue
                mp = _decode_udev_escape(parts[1])
                opts = parts[3].split(",")
                for opt in opts:
                    if opt.startswith("x-gvfs-name="):
                        val = _decode_udev_escape(opt.split("=", 1)[1]).strip()
                        if val:
                            labels[mp] = val
    except Exception:
        pass

    # 2. /dev/disk/by-label/* matched against /proc/mounts (fast, no subprocesses)
    dev_to_label = {}
    by_label = Path("/dev/disk/by-label")
    if by_label.is_dir():
        try:
            for entry in by_label.iterdir():
                try:
                    real_dev = os.path.realpath(entry)
                    dev_to_label[real_dev] = _decode_udev_escape(entry.name)
                except OSError:
                    pass
        except OSError:
            pass

    if dev_to_label:
        try:
            for line in Path("/proc/mounts").read_text(encoding="utf-8", errors="ignore").splitlines():
                parts = line.split()
                if len(parts) < 2:
                    continue
                dev = parts[0]
                mp = _decode_udev_escape(parts[1])
                if mp in labels:
                    continue
                if dev.startswith("/dev/"):
                    real_dev = os.path.realpath(dev)
                    if real_dev in dev_to_label:
                        labels[mp] = dev_to_label[real_dev]
        except Exception:
            pass

    # 3. lsblk fallback for LABEL / PARTLABEL
    try:
        res = subprocess.run(
            ["lsblk", "-Jno", "NAME,LABEL,PARTLABEL,MOUNTPOINT,MOUNTPOINTS"],
            capture_output=True, text=True, timeout=2,
        )
        if res.returncode == 0 and res.stdout.strip():
            data = json.loads(res.stdout)
            def walk_devs(devs):
                for dev in devs:
                    label = (dev.get("label") or dev.get("partlabel") or "").strip()
                    if label:
                        for mp_key in ("mountpoint", "mountpoints"):
                            mp = dev.get(mp_key)
                            if isinstance(mp, list):
                                for m in mp:
                                    if m and m not in labels:
                                        labels[m] = label
                            elif isinstance(mp, str) and mp and mp not in labels:
                                labels[mp] = label
                    walk_devs(dev.get("children", []))
            walk_devs(data.get("blockdevices", []))
    except Exception:
        pass

    return labels


def _discover_mount_locations():
    """Discover mounted drives with friendly labels."""
    mount_labels = _get_mount_labels()
    found = []
    seen_paths = set()
    for base in [Path(f"/run/media/{os.getuid()}"), Path(f"/run/media/{HOME.name}"), Path("/mnt")]:
        if base.is_dir():
            try:
                for m in sorted(base.iterdir()):
                    if m.is_dir() and (os.path.ismount(m) or any(m.iterdir())):
                        mp = str(m)
                        if mp in seen_paths:
                            continue
                        seen_paths.add(mp)
                        label = mount_labels.get(mp, m.name)
                        found.append({"id": f"mnt-{m.name}", "label": label, "path": mp, "glyph": "external"})
            except Exception:
                pass
    return found


def default_sidebar_categories():
    favorites = [
        {"id": "airdrop", "label": "AirDrop", "path": "finder://airdrop", "glyph": "airdrop"},
        {"id": "home", "label": "Home", "path": "finder://home", "glyph": "home"},
        {"id": "recents", "label": "Recents", "path": "finder://recents", "glyph": "clock"},
        {"id": "applications", "label": "Applications", "path": "finder://applications", "glyph": "apps"},
        {"id": "desktop", "label": "Desktop", "path": str(HOME / "Desktop"), "glyph": "desktop"},
        {"id": "documents", "label": "Documents", "path": str(HOME / "Documents"), "glyph": "doc"},
        {"id": "downloads", "label": "Downloads", "path": str(HOME / "Downloads"), "glyph": "downloads"},
    ]
    for extra, g in [("Pictures", "photo"), ("Music", "music"), ("Projects", "folder")]:
        ep = HOME / extra
        if ep.is_dir():
            favorites.append({"id": extra.lower(), "label": extra, "path": str(ep), "glyph": g})

    cloud = [
        {"id": "icloud", "label": "iCloud Drive", "path": str(HOME / "iCloud Drive"), "glyph": "cloud"},
        {"id": "shared", "label": "Shared", "path": str(HOME / "Public") if (HOME / "Public").exists() else "finder://network", "glyph": "shared"},
    ]
    locations = [{"id": "root", "label": "Macintosh HD", "path": "/", "glyph": "drive"}]
    locations.extend(_discover_mount_locations())
    locations.append({"id": "network", "label": "Network", "path": "finder://network", "glyph": "network"})
    locations.append({"id": "trash", "label": "Trash", "path": "finder://trash", "glyph": "trash"})

    return [
        {"id": "favorites", "label": "Favorites", "items": favorites, "isCustom": False},
        {"id": "locations", "label": "Locations", "items": locations, "isCustom": False},
        {"id": "cloud", "label": "iCloud", "items": cloud, "isCustom": False},
    ]


def _sync_sidebar_mounts(categories):
    """Keep auto-discovered drive entries and labels in sync with live mounts."""
    live_mounts = _discover_mount_locations()
    live_by_path = {m["path"]: m for m in live_mounts}
    for cat in categories:
        if cat.get("id") != "locations":
            continue
        existing = cat.get("items", [])
        updated = []
        seen_paths = set()
        for it in existing:
            it_id = it.get("id", "")
            it_path = it.get("path", "")
            if it_id.startswith("mnt-"):
                if it_path in live_by_path:
                    updated.append(live_by_path[it_path])
                    seen_paths.add(it_path)
            else:
                updated.append(it)
                seen_paths.add(it_path)
        # Insert any newly mounted drives before Network / Trash
        new_items = [m for m in live_mounts if m["path"] not in seen_paths]
        if new_items:
            insert_idx = len(updated)
            for idx, it in enumerate(updated):
                if it.get("id") in ("network", "trash") or it.get("path") in ("finder://network", "finder://trash"):
                    insert_idx = idx
                    break
            updated = updated[:insert_idx] + new_items + updated[insert_idx:]
        cat["items"] = updated
    return categories


def load_sidebar():
    with SIDEBAR_LOCK:
        if SIDEBAR_PATH.exists():
            try:
                data = json.loads(SIDEBAR_PATH.read_text(encoding="utf-8"))
                if isinstance(data, list) and len(data) > 0:
                    return _sync_sidebar_mounts(data)
            except Exception:
                pass
        defs = default_sidebar_categories()
        save_sidebar(defs)
        return defs


def save_sidebar(categories):
    with SIDEBAR_LOCK:
        try:
            SIDEBAR_PATH.write_text(json.dumps(categories, ensure_ascii=False, indent=2), encoding="utf-8")
        except Exception:
            pass


def handle_sidebar(cmd):
    categories = load_sidebar()
    favorites = []
    locations = []
    cloud = []
    for cat in categories:
        cid = cat.get("id", "")
        if cid == "favorites":
            favorites = cat.get("items", [])
        elif cid == "locations":
            locations = cat.get("items", [])
        elif cid == "cloud":
            cloud = cat.get("items", [])
    emit({
        "event": "sidebar",
        "categories": categories,
        "favorites": favorites,
        "locations": locations,
        "cloud": cloud,
        "tags": TAG_DEFS,
        "hfsTool": _detect_hfs_tool(),
    })


def handle_add_sidebar_item(cmd):
    cat_id = cmd.get("categoryId", "favorites")
    label = cmd.get("label", "").strip()
    path = cmd.get("path", "").strip()
    glyph = cmd.get("glyph", "folder")
    if not path:
        return
    if not label:
        label = Path(path).name or path
    item_id = hashlib.sha1(path.encode("utf-8")).hexdigest()[:8]
    categories = load_sidebar()
    found = False
    for cat in categories:
        if cat.get("id") == cat_id:
            items = cat.setdefault("items", [])
            if not any(it.get("path") == path for it in items):
                items.append({"id": item_id, "label": label, "path": path, "glyph": glyph})
            found = True
            break
    if not found and categories:
        categories[0].setdefault("items", []).append({"id": item_id, "label": label, "path": path, "glyph": glyph})
    save_sidebar(categories)
    handle_sidebar(cmd)


def handle_remove_sidebar_item(cmd):
    target_path = cmd.get("path", "")
    target_id = cmd.get("id", "")
    categories = load_sidebar()
    for cat in categories:
        items = cat.get("items", [])
        cat["items"] = [it for it in items if it.get("path") != target_path and it.get("id") != target_id]
    save_sidebar(categories)
    handle_sidebar(cmd)


def handle_move_sidebar_item(cmd):
    cat_id = cmd.get("categoryId", "")
    target_path = cmd.get("path", "")
    direction = int(cmd.get("dir", 0))
    categories = load_sidebar()
    for cat in categories:
        if not cat_id or cat.get("id") == cat_id:
            items = cat.get("items", [])
            idx = -1
            for i, it in enumerate(items):
                if it.get("path") == target_path or it.get("id") == target_path:
                    idx = i
                    break
            if idx >= 0:
                nidx = idx + direction
                if 0 <= nidx < len(items):
                    items[idx], items[nidx] = items[nidx], items[idx]
                    save_sidebar(categories)
                    break
    handle_sidebar(cmd)


def handle_reorder_sidebar_item(cmd):
    """Drag-reorder: move item from fromIndex to toIndex within a category."""
    cat_id = cmd.get("categoryId", "")
    from_idx = int(cmd.get("fromIndex", -1))
    to_idx = int(cmd.get("toIndex", -1))
    if from_idx < 0 or to_idx < 0 or from_idx == to_idx:
        handle_sidebar(cmd)
        return
    categories = load_sidebar()
    for cat in categories:
        if cat.get("id") == cat_id:
            items = cat.get("items", [])
            if 0 <= from_idx < len(items) and 0 <= to_idx <= len(items):
                item = items.pop(from_idx)
                # Adjust target index after removal
                if to_idx > from_idx:
                    to_idx -= 1
                to_idx = max(0, min(len(items), to_idx))
                items.insert(to_idx, item)
                save_sidebar(categories)
            break
    handle_sidebar(cmd)


def handle_add_sidebar_category(cmd):
    label = cmd.get("label", "New Section").strip() or "New Section"
    cat_id = "custom-" + hashlib.sha1(f"{label}:{time.time()}".encode("utf-8")).hexdigest()[:8]
    categories = load_sidebar()
    categories.append({"id": cat_id, "label": label, "items": [], "isCustom": True})
    save_sidebar(categories)
    handle_sidebar(cmd)


def handle_remove_sidebar_category(cmd):
    cat_id = cmd.get("categoryId", "")
    categories = load_sidebar()
    categories = [cat for cat in categories if cat.get("id") != cat_id]
    save_sidebar(categories)
    handle_sidebar(cmd)


def handle_move_sidebar_category(cmd):
    cat_id = cmd.get("categoryId", "")
    direction = int(cmd.get("dir", 0))
    categories = load_sidebar()
    idx = -1
    for i, cat in enumerate(categories):
        if cat.get("id") == cat_id:
            idx = i
            break
    if idx >= 0:
        nidx = idx + direction
        if 0 <= nidx < len(categories):
            categories[idx], categories[nidx] = categories[nidx], categories[idx]
            save_sidebar(categories)
    handle_sidebar(cmd)


def handle_reset_sidebar(cmd):
    if SIDEBAR_PATH.exists():
        try:
            SIDEBAR_PATH.unlink()
        except Exception:
            pass
    handle_sidebar(cmd)


def handle_open(cmd):
    path_str = cmd.get("path", "")
    p = Path(path_str)
    if not p.exists():
        return
    record_recent(str(p))
    if p.suffix.lower() == ".desktop":
        subprocess.Popen(["gio", "launch", path_str], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        return
    open_sh = CONFIG_DIR / "scripts" / "open-path.sh"
    if open_sh.exists():
        subprocess.Popen(["bash", str(open_sh), path_str], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    else:
        subprocess.Popen(["xdg-open", path_str], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def handle_mkdir(cmd):
    parent = Path(cmd.get("parent", str(HOME)))
    name = cmd.get("name", "untitled folder").strip() or "untitled folder"
    target = parent / name
    i = 2
    while target.exists():
        target = parent / f"{name} {i}"
        i += 1
    target.mkdir(parents=True, exist_ok=True)
    _push_undo({"type": "created", "paths": [str(target)]})
    emit({"event": "mutated", "path": str(parent), "select": str(target)})


def handle_rename(cmd):
    old_path = Path(cmd.get("path", ""))
    new_name = cmd.get("newName", "").strip()
    if not old_path.exists() or not new_name or "/" in new_name:
        return
    new_path = old_path.parent / new_name
    if new_path.exists():
        emit({"event": "error", "message": f'"{new_name}" already exists.'})
        return
    old_path.rename(new_path)
    meta = load_meta()
    if str(old_path) in meta.get("tags", {}):
        meta["tags"][str(new_path)] = meta["tags"].pop(str(old_path))
    if str(old_path) in meta.get("folderColors", {}):
        meta["folderColors"][str(new_path)] = meta["folderColors"].pop(str(old_path))
    save_meta(meta)
    _push_undo({"type": "rename", "pairs": [(str(old_path), str(new_path))]})
    emit({"event": "mutated", "path": str(old_path.parent), "select": str(new_path)})


def handle_bulk_rename(cmd):
    """Bulk rename with two modes: 'template' and 'findReplace'."""
    paths = cmd.get("paths", [])
    mode = cmd.get("mode", "template")
    if not paths:
        return

    meta = load_meta()
    renamed = []
    rename_pairs = []
    parent_dirs = set()

    if mode == "template":
        template = cmd.get("template", "{name}")
        start = max(1, int(cmd.get("startNumber", 1)))
        pad = max(1, int(cmd.get("padding", 1)))

        for i, p_str in enumerate(paths):
            p = Path(p_str)
            if not p.exists():
                continue
            stem = p.stem
            ext = p.suffix  # includes the dot
            counter = start + i
            counter_str = str(counter).zfill(pad)

            new_name = template
            new_name = new_name.replace("{name}", stem)
            new_name = new_name.replace("{n}", counter_str)
            new_name = new_name.replace("{ext}", ext.lstrip(".") if ext else "")

            # If the template doesn't include the extension and the original had one, append it
            if ext and not new_name.endswith(ext) and "{ext}" not in template:
                new_name += ext

            new_path = p.parent / new_name
            if new_path == p:
                continue
            if new_path.exists():
                continue  # skip conflicts silently
            p.rename(new_path)
            # migrate metadata
            if str(p) in meta.get("tags", {}):
                meta["tags"][str(new_path)] = meta["tags"].pop(str(p))
            if str(p) in meta.get("folderColors", {}):
                meta["folderColors"][str(new_path)] = meta["folderColors"].pop(str(p))
            renamed.append(str(new_path))
            rename_pairs.append((str(p), str(new_path)))
            parent_dirs.add(str(p.parent))

    elif mode == "findReplace":
        find = cmd.get("find", "")
        replace = cmd.get("replace", "")
        case_sensitive = cmd.get("caseSensitive", True)
        if not find:
            return

        for p_str in paths:
            p = Path(p_str)
            if not p.exists():
                continue
            old_name = p.name
            if case_sensitive:
                if find not in old_name:
                    continue
                new_name = old_name.replace(find, replace)
            else:
                lower_name = old_name.lower()
                lower_find = find.lower()
                if lower_find not in lower_name:
                    continue
                # case-insensitive replace
                result = []
                i = 0
                while i < len(old_name):
                    if old_name[i:i+len(find)].lower() == lower_find:
                        result.append(replace)
                        i += len(find)
                    else:
                        result.append(old_name[i])
                        i += 1
                new_name = "".join(result)

            if new_name == old_name or not new_name.strip():
                continue
            new_path = p.parent / new_name
            if new_path.exists():
                continue
            p.rename(new_path)
            if str(p) in meta.get("tags", {}):
                meta["tags"][str(new_path)] = meta["tags"].pop(str(p))
            if str(p) in meta.get("folderColors", {}):
                meta["folderColors"][str(new_path)] = meta["folderColors"].pop(str(p))
            renamed.append(str(new_path))
            rename_pairs.append((str(p), str(new_path)))
            parent_dirs.add(str(p.parent))

    if renamed:
        save_meta(meta)
        _push_undo({"type": "rename", "pairs": rename_pairs})
    for d in parent_dirs:
        emit({"event": "mutated", "path": d})


def handle_duplicate(cmd):
    paths = cmd.get("paths") or ([cmd.get("path", "")] if cmd.get("path") else [])
    last_dst = ""
    parent = ""
    created = []
    for ps in paths:
        src = Path(ps)
        if not src.exists():
            continue
        parent = str(src.parent)
        stem, suf = src.stem, src.suffix
        dst = src.parent / f"{stem} copy{suf}"
        i = 2
        while dst.exists():
            dst = src.parent / f"{stem} copy {i}{suf}"
            i += 1
        if src.is_dir():
            shutil.copytree(src, dst)
        else:
            shutil.copy2(src, dst)
        last_dst = str(dst)
        created.append(last_dst)
    if created:
        _push_undo({"type": "created", "paths": created})
    if parent:
        emit({"event": "mutated", "path": parent, "select": last_dst})


def handle_make_alias(cmd):
    paths = cmd.get("paths") or ([cmd.get("path", "")] if cmd.get("path") else [])
    last_dst = ""
    parent = ""
    created = []
    for ps in paths:
        src = Path(ps)
        if not src.exists():
            continue
        parent = str(src.parent)
        stem, suf = src.stem, src.suffix
        dst = src.parent / f"{stem} alias{suf}"
        i = 2
        while dst.exists() or dst.is_symlink():
            dst = src.parent / f"{stem} alias {i}{suf}"
            i += 1
        os.symlink(str(src), str(dst))
        last_dst = str(dst)
        created.append(last_dst)
    if created:
        _push_undo({"type": "created", "paths": created})
    if parent:
        emit({"event": "mutated", "path": parent, "select": last_dst})


def _trash_one_recorded(ps):
    p = Path(ps)
    if not p.exists() and not p.is_symlink():
        return None
    before = set(TRASH_INFO.glob("*.trashinfo")) if TRASH_INFO.is_dir() else set()
    res = subprocess.run(["gio", "trash", ps], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    if res.returncode != 0 and (p.exists() or p.is_symlink()):
        TRASH_FILES.mkdir(parents=True, exist_ok=True)
        TRASH_INFO.mkdir(parents=True, exist_ok=True)
        dst = TRASH_FILES / p.name
        if dst.exists() or dst.is_symlink():
            dst = TRASH_FILES / f"{p.stem}-{int(time.time())}{p.suffix}"
        shutil.move(ps, str(dst))
        info_path = TRASH_INFO / f"{dst.name}.trashinfo"
        info_path.write_text(f"[Trash Info]\nPath={ps}\nDeletionDate={time.strftime('%Y-%m-%dT%H:%M:%S')}\n", encoding="utf-8")
        return {"orig": ps, "trashed": str(dst), "info": str(info_path)}
    after = set(TRASH_INFO.glob("*.trashinfo")) if TRASH_INFO.is_dir() else set()
    created_infos = sorted(after - before, key=lambda x: x.stat().st_mtime if x.exists() else 0, reverse=True)
    for info_path in created_infos:
        trashed_file = TRASH_FILES / info_path.stem
        if trashed_file.exists() or trashed_file.is_symlink():
            return {"orig": ps, "trashed": str(trashed_file), "info": str(info_path)}
    return {"orig": ps, "trashed": "", "info": ""}


def _restore_one_recorded(rec):
    trashed = Path(rec.get("trashed", "")) if rec.get("trashed") else None
    orig = Path(rec.get("orig", "")) if rec.get("orig") else None
    info = Path(rec.get("info", "")) if rec.get("info") else None
    if not orig or not trashed or (not trashed.exists() and not trashed.is_symlink()):
        return False
    orig.parent.mkdir(parents=True, exist_ok=True)
    dst = orig
    if dst.exists() or dst.is_symlink():
        dst = _unique_paste_path(orig)
    shutil.move(str(trashed), str(dst))
    if info and info.is_file():
        info.unlink(missing_ok=True)
    return str(dst)


def handle_trash(cmd):
    paths = cmd.get("paths", [])
    valid = [ps for ps in paths if Path(ps).exists() or Path(ps).is_symlink()]
    if not valid:
        return
    parent = str(Path(valid[0]).parent)
    op = OpContext("trash", f"Moving {len(valid)} item{'s' if len(valid) != 1 else ''} to Bin…",
                   total_items=len(valid), pausable=True, cancellable=True, dest="finder://trash")
    op.start()
    trashed = []
    try:
        for idx, ps in enumerate(valid):
            if op.wait_if_paused_or_cancelled():
                break
            p = Path(ps)
            parent = str(p.parent)
            op.update(done_items=idx, detail=f"{idx + 1} of {len(valid)} · {p.name}", force=(idx == 0))
            rec = _trash_one_recorded(ps)
            if rec:
                trashed.append(rec)
            op.update(done_items=idx + 1, detail=f"{idx + 1} of {len(valid)} · {p.name}")
    finally:
        op.finish()
    if trashed:
        _push_undo({"type": "trash", "items": trashed})
    emit({"event": "mutated", "path": parent})


def handle_empty_trash(cmd):
    for d in (TRASH_FILES, TRASH_INFO):
        if d.is_dir():
            for entry in d.iterdir():
                try:
                    if entry.is_dir() and not entry.is_symlink():
                        shutil.rmtree(entry, ignore_errors=True)
                    else:
                        entry.unlink(missing_ok=True)
                except Exception:
                    pass
    emit({"event": "mutated", "path": "finder://trash"})


def handle_list_apps(cmd):
    ps = cmd.get("path", "")
    dark = bool(cmd.get("dark", True))
    mime, _ = mimetypes.guess_type(ps)
    if not mime and ps:
        try:
            r = subprocess.run(["xdg-mime", "query", "filetype", ps], capture_output=True, text=True, timeout=2)
            if r.returncode == 0 and r.stdout.strip():
                mime = r.stdout.strip()
        except Exception:
            pass
    mime = mime or "application/octet-stream"
    default_desktop = ""
    try:
        r = subprocess.run(["xdg-mime", "query", "default", mime], capture_output=True, text=True, timeout=2)
        if r.returncode == 0:
            default_desktop = r.stdout.strip()
    except Exception:
        pass

    app_dirs = [
        HOME / ".local" / "share" / "applications",
        Path("/usr/local/share/applications"),
        Path("/usr/share/applications"),
    ]
    seen = set()
    apps = []
    for d in app_dirs:
        if not d.is_dir():
            continue
        try:
            for f in d.iterdir():
                if f.suffix != ".desktop" or f.name in seen:
                    continue
                seen.add(f.name)
                try:
                    txt = f.read_text(encoding="utf-8", errors="replace")
                except Exception:
                    continue
                in_entry = False
                name = exec_cmd = icon_name = ""
                no_display = False
                for raw in txt.splitlines():
                    s = raw.strip()
                    if s.startswith("["):
                        in_entry = (s == "[Desktop Entry]")
                        continue
                    if not in_entry or "=" not in s:
                        continue
                    k, v = s.split("=", 1)
                    if k == "Name" and not name:
                        name = v.strip()
                    elif k == "Exec" and not exec_cmd:
                        exec_cmd = v.strip()
                    elif k == "Icon" and not icon_name:
                        icon_name = v.strip()
                    elif k == "NoDisplay" and v.strip().lower() == "true":
                        no_display = True
                    elif k == "Type" and v.strip() != "Application":
                        no_display = True
                if no_display or not name or not exec_cmd:
                    continue
                icon_path = ICONS.lookup([icon_name, "application-x-executable"], dark=dark) if icon_name else ""
                apps.append({
                    "desktopId": f.name,
                    "name": name,
                    "exec": exec_cmd,
                    "icon": icon_path,
                    "isDefault": f.name == default_desktop,
                })
        except Exception:
            continue
    apps.sort(key=lambda a: (0 if a["isDefault"] else 1, a["name"].lower()))
    emit({"event": "appsList", "path": ps, "mime": mime, "defaultDesktop": default_desktop, "apps": apps})


def handle_open_with(cmd):
    ps = cmd.get("path", "")
    exec_str = cmd.get("exec", "")
    app = cmd.get("app", "")
    desktop_id = cmd.get("desktopId", "")
    mime = cmd.get("mime", "")
    set_default = bool(cmd.get("setDefault", False))
    if not ps or not Path(ps).exists():
        return
    record_recent(str(Path(ps)))
    if set_default and desktop_id and mime:
        try:
            subprocess.run(["xdg-mime", "default", desktop_id, mime], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=3)
        except Exception:
            pass
    if exec_str:
        import shlex
        tokens = shlex.split(exec_str)
        cleaned = []
        replaced = False
        for t in tokens:
            if t in ("%f", "%F", "%u", "%U"):
                cleaned.append(ps)
                replaced = True
            elif t.startswith("%"):
                continue
            else:
                cleaned.append(t)
        if not replaced:
            cleaned.append(ps)
        if cleaned:
            subprocess.Popen(cleaned, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
            return
    if app:
        subprocess.Popen([app, ps], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    else:
        subprocess.Popen(["xdg-open", ps], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)


def find_7z_bin():
    for name in ("7z", "7zz", "7za"):
        found = shutil.which(name)
        if found:
            return found
    return ""


def handle_compress(cmd):
    paths = [Path(p) for p in cmd.get("paths", []) if Path(p).exists()]
    if not paths:
        return
    parent = paths[0].parent
    fmt = cmd.get("format", "zip").lower().lstrip(".")
    if fmt not in ("zip", "tar.gz", "tar.xz", "7z"):
        fmt = "zip"
    raw_name = (cmd.get("name", "") or "").strip()
    if raw_name:
        for sfx in (".zip", ".tar.gz", ".tar.xz", ".7z"):
            if raw_name.lower().endswith(sfx):
                raw_name = raw_name[:-len(sfx)]
                break
    base_name = raw_name or (paths[0].stem if len(paths) == 1 else "Archive")
    password = cmd.get("password", "") or ""

    out_file = parent / f"{base_name}.{fmt}"
    i = 2
    while out_file.exists():
        out_file = parent / f"{base_name} {i}.{fmt}"
        i += 1

    seven_z = find_7z_bin()

    emit({"event": "busy", "label": f"Compressing {out_file.name}…"})
    op = OpContext("compress", f"Compressing {out_file.name}…", total_items=len(paths), pausable=True, cancellable=True, dest=str(parent))
    op.start()
    try:
        def _run_cancellable(args):
            proc = subprocess.Popen(args, cwd=str(parent), stdin=subprocess.DEVNULL,
                                    stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            op._proc = proc
            while proc.poll() is None:
                if op.wait_if_paused_or_cancelled():
                    try:
                        proc.kill()
                    except Exception:
                        pass
                    return None
                time.sleep(0.15)
            out, err = proc.communicate()
            op._proc = None
            return subprocess.CompletedProcess(args, proc.returncode, out, err)

        if fmt == "zip" and password:
            if shutil.which("zip"):
                args = ["zip", "-1", "-r", "-q", "-P", password, str(out_file)] + [p.name for p in paths]
                res = _run_cancellable(args)
                if res is None:
                    out_file.unlink(missing_ok=True)
                    return
                if res.returncode != 0:
                    emit({"event": "error", "message": res.stderr.strip() or "Zip compression failed"})
                    return
            elif seven_z:
                args = [seven_z, "a", "-y", "-mx=1", "-tzip", "-mem=AES256", f"-p{password}", str(out_file)] + [p.name for p in paths]
                res = _run_cancellable(args)
                if res is None:
                    out_file.unlink(missing_ok=True)
                    return
                if res.returncode != 0:
                    emit({"event": "error", "message": res.stderr.strip() or "Zip compression failed"})
                    return
            else:
                emit({"event": "error", "message": "Neither zip nor 7z is installed for password-protected zip"})
                return
        elif fmt == "7z":
            if seven_z:
                args = [seven_z, "a", "-y", "-mx=3", "-t7z"]
                if password:
                    args += ["-mhe=on", f"-p{password}"]
                args.append(str(out_file))
                args += [p.name for p in paths]
                res = _run_cancellable(args)
                if res is None:
                    out_file.unlink(missing_ok=True)
                    return
                if res.returncode != 0:
                    emit({"event": "error", "message": res.stderr.strip() or "7z compression failed"})
                    return
            elif shutil.which("bsdtar") and not password:
                args = ["bsdtar", "-a", "-cf", str(out_file)] + [p.name for p in paths]
                res = _run_cancellable(args)
                if res is None:
                    out_file.unlink(missing_ok=True)
                    return
                if res.returncode != 0:
                    emit({"event": "error", "message": res.stderr.strip() or "7z compression failed"})
                    return
            else:
                emit({"event": "error", "message": "7z (p7zip) is not installed on this system"})
                return
        elif fmt in ("tar.gz", "tar.xz"):
            mode_str = "w:gz" if fmt == "tar.gz" else "w:xz"
            kw = {"compresslevel": 3} if fmt == "tar.gz" else {}
            with tarfile.open(out_file, mode_str, **kw) as tf:
                for idx, p in enumerate(paths):
                    if op.wait_if_paused_or_cancelled():
                        out_file.unlink(missing_ok=True)
                        return
                    op.update(done_items=idx, detail=f"{idx + 1} of {len(paths)} · {p.name}", force=(idx == 0))
                    tf.add(p, arcname=p.name)
                    op.update(done_items=idx + 1, detail=f"{idx + 1} of {len(paths)} · {p.name}")
        else:
            all_files = []
            for p in paths:
                if p.is_dir():
                    for root_dir, _, files in os.walk(p):
                        for fn in files:
                            all_files.append(Path(root_dir) / fn)
                else:
                    all_files.append(p)
            op.total_items = max(1, len(all_files))
            with zipfile.ZipFile(out_file, "w", zipfile.ZIP_DEFLATED, compresslevel=1) as zf:
                for idx, fp in enumerate(all_files):
                    if op.wait_if_paused_or_cancelled():
                        out_file.unlink(missing_ok=True)
                        return
                    op.update(done_items=idx, detail=f"{idx + 1} of {len(all_files)} · {fp.name}", force=(idx == 0))
                    zf.write(fp, fp.relative_to(parent))
                    op.update(done_items=idx + 1, detail=f"{idx + 1} of {len(all_files)} · {fp.name}")
        emit({"event": "mutated", "path": str(parent), "select": str(out_file)})
    finally:
        op.finish()
        emit({"event": "busyDone"})


def handle_extract(cmd):
    ps = cmd.get("path", "")
    password = cmd.get("password", "")
    p = Path(ps)
    if not p.exists() or not p.is_file():
        return
    try:
        if p.stat().st_size == 0:
            emit({"event": "error", "message": f'"{p.name}" is empty (0 bytes)'})
            return
    except OSError:
        return
    parent = p.parent
    stem = p.name
    for sfx in (".tar.gz", ".tar.xz", ".tar.bz2", ".tgz", ".zip", ".rar", ".tar", ".7z"):
        if stem.lower().endswith(sfx):
            stem = stem[:-len(sfx)]
            break
    out_dir = parent / stem
    i = 2
    while out_dir.exists():
        out_dir = parent / f"{stem} {i}"
        i += 1
    out_dir.mkdir(parents=True, exist_ok=True)
    lower = p.name.lower()

    def cleanup_empty():
        try:
            if out_dir.exists() and not any(out_dir.iterdir()):
                out_dir.rmdir()
        except Exception:
            pass

    emit({"event": "busy", "label": f"Extracting {p.name}…"})
    op = OpContext("extract", f"Extracting {p.name}…", pausable=True, cancellable=True, dest=str(out_dir))
    op.start()
    try:
        if lower.endswith(".zip"):
            try:
                with zipfile.ZipFile(p, "r") as zf:
                    pwd_bytes = password.encode("utf-8") if password else None
                    members = zf.infolist()
                    op.total_items = max(1, len(members))
                    for idx, m in enumerate(members):
                        if op.wait_if_paused_or_cancelled():
                            cleanup_empty()
                            return
                        op.update(done_items=idx, detail=f"{idx + 1} of {len(members)} · {Path(m.filename).name}", force=(idx == 0))
                        zf.extract(m, out_dir, pwd=pwd_bytes)
                        op.update(done_items=idx + 1, detail=f"{idx + 1} of {len(members)} · {Path(m.filename).name}")
                emit({"event": "mutated", "path": str(parent), "select": str(out_dir)})
                return
            except RuntimeError as e:
                msg = str(e).lower()
                if "encrypted" in msg or "password" in msg:
                    cleanup_empty()
                    emit({"event": "extractPasswordRequired", "path": ps, "wrongPassword": bool(password)})
                    return
                # Fallback to 7z/unzip for AES-encrypted zips unsupported by Python's zipfile
            except Exception:
                pass

        if lower.endswith((".tar", ".tar.gz", ".tgz", ".tar.xz", ".tar.bz2")):
            with tarfile.open(p, "r:*") as tf:
                members = tf.getmembers()
                op.total_items = max(1, len(members))
                for idx, m in enumerate(members):
                    if op.wait_if_paused_or_cancelled():
                        cleanup_empty()
                        return
                    op.update(done_items=idx, detail=f"{idx + 1} of {len(members)} · {Path(m.name).name}", force=(idx == 0))
                    tf.extract(m, out_dir)
                    op.update(done_items=idx + 1, detail=f"{idx + 1} of {len(members)} · {Path(m.name).name}")
            emit({"event": "mutated", "path": str(parent), "select": str(out_dir)})
            return

        # .rar, .7z, or AES-encrypted .zip via 7z / unzip / bsdtar
        seven_z = find_7z_bin()
        cmd_args = None
        if seven_z:
            p_arg = f"-p{password}" if password else "-p"
            cmd_args = [seven_z, "x", str(p), f"-o{out_dir}", "-y", p_arg]
        elif lower.endswith(".zip") and shutil.which("unzip"):
            cmd_args = ["unzip", "-o", "-q", "-P", password or "", str(p), "-d", str(out_dir)]
        elif shutil.which("bsdtar"):
            cmd_args = ["bsdtar", "-xf", str(p), "-C", str(out_dir)]
        else:
            cleanup_empty()
            emit({"event": "error", "message": "No extraction tool available for this archive"})
            return

        proc = subprocess.Popen(cmd_args, stdin=subprocess.DEVNULL, start_new_session=True,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        op._proc = proc
        while proc.poll() is None:
            if op.wait_if_paused_or_cancelled():
                try:
                    proc.kill()
                except Exception:
                    pass
                cleanup_empty()
                return
            time.sleep(0.15)
        out_txt, err_txt = proc.communicate()
        op._proc = None
        res = subprocess.CompletedProcess(cmd_args, proc.returncode, out_txt, err_txt)

        if res.returncode != 0:
            combined = (res.stdout + "\n" + res.stderr).lower()
            cleanup_empty()
            if "password" in combined or "encrypted" in combined or "wrong" in combined or "crc failed" in combined or "passphrase" in combined or res.returncode == 82:
                emit({"event": "extractPasswordRequired", "path": ps, "wrongPassword": bool(password)})
                return
            if "end-of-central-directory" in combined or "not a zipfile" in combined or "cannot find zipfile directory" in combined:
                emit({"event": "error", "message": f'"{p.name}" is not a valid or complete archive'})
                return
            err_lines = [ln.strip() for ln in (res.stderr or "").splitlines() if ln.strip() and not ln.strip().startswith("[")]
            err_msg = err_lines[-1] if err_lines else "Extraction failed"
            if len(err_msg) > 120:
                err_msg = err_msg[:117] + "…"
            emit({"event": "error", "message": err_msg})
            return
        emit({"event": "mutated", "path": str(parent), "select": str(out_dir)})
    finally:
        op.finish()
        emit({"event": "busyDone"})


def _paste_info(path):
    try:
        st = path.stat()
        info = {
            "name": path.name,
            "isDir": path.is_dir(),
            "size": st.st_size,
            "modified": int(st.st_mtime),
        }
        if path.is_dir():
            try:
                info["children"] = sorted(child.name for child in path.iterdir())[:200]
            except OSError:
                info["children"] = []
        return info
    except OSError:
        return {"name": path.name, "isDir": path.is_dir(), "size": 0, "modified": 0}


def _paste_differences(source, destination):
    if source.is_dir() and destination.is_dir():
        try:
            left = {child.name for child in source.iterdir()}
            right = {child.name for child in destination.iterdir()}
            return {"kind": "folder", "onlyIncoming": sorted(left - right)[:80], "onlyExisting": sorted(right - left)[:80],
                    "inBoth": sorted(left & right)[:80]}
        except OSError:
            return {"kind": "folder", "onlyIncoming": [], "onlyExisting": [], "inBoth": []}
    try:
        if source.stat().st_size > 131072 or destination.stat().st_size > 131072:
            return {"kind": "binary", "same": False}
        left = source.read_bytes()
        right = destination.read_bytes()
        if left == right:
            return {"kind": "same", "same": True}
        if b"\0" in left or b"\0" in right:
            return {"kind": "binary", "same": False}
        left_lines = left.decode("utf-8", errors="replace").splitlines()
        right_lines = right.decode("utf-8", errors="replace").splitlines()
        diff = list(difflib.unified_diff(right_lines, left_lines, fromfile="Existing", tofile="Incoming", lineterm=""))
        return {"kind": "text", "same": False, "lines": diff[:80]}
    except OSError:
        return {"kind": "binary", "same": False}


def _unique_paste_path(path):
    suffix = "".join(path.suffixes)
    stem = path.name[:-len(suffix)] if suffix else path.name
    index = 1
    while True:
        extra = " copy" if index == 1 else f" copy {index}"
        candidate = path.with_name(f"{stem}{extra}{suffix}")
        if not candidate.exists() and not candidate.is_symlink():
            return candidate
        index += 1


def _remove_paste_target(path):
    if path.is_symlink() or not path.is_dir():
        path.unlink()
    else:
        shutil.rmtree(path)


def _measure_path_bytes(path: Path) -> int:
    try:
        if path.is_symlink():
            return 0
        if path.is_file():
            return path.stat().st_size
        if path.is_dir():
            total = 0
            for root_dir, _, files in os.walk(path):
                for fn in files:
                    try:
                        fp = Path(root_dir) / fn
                        if not fp.is_symlink():
                            total += fp.stat().st_size
                    except OSError:
                        pass
            return total
    except OSError:
        pass
    return 0


def _copy_file_with_op(src: Path, dst: Path, op: OpContext = None) -> bool:
    buf_size = 512 * 1024
    try:
        with open(src, "rb") as fsrc, open(dst, "wb") as fdst:
            while True:
                if op is not None and op.wait_if_paused_or_cancelled():
                    try:
                        dst.unlink(missing_ok=True)
                    except OSError:
                        pass
                    return False
                buf = fsrc.read(buf_size)
                if not buf:
                    break
                fdst.write(buf)
                if op is not None:
                    op.update(done_bytes=op.done_bytes + len(buf),
                              detail=f"{format_size(op.done_bytes + len(buf))} / {format_size(op.total_bytes)} · {src.name}" if op.total_bytes > 0 else src.name)
        shutil.copystat(src, dst)
        return True
    except Exception:
        if op is not None and op.cancelled:
            try:
                dst.unlink(missing_ok=True)
            except OSError:
                pass
            return False
        raise


def _copy_tree_with_op(src: Path, dst: Path, op: OpContext = None) -> bool:
    dst.mkdir(parents=True, exist_ok=True)
    for root_dir, dirs, files in os.walk(src):
        if op is not None and op.wait_if_paused_or_cancelled():
            return False
        rel = Path(root_dir).relative_to(src)
        out_root = dst / rel
        out_root.mkdir(parents=True, exist_ok=True)
        for d in dirs:
            d_src = Path(root_dir) / d
            d_dst = out_root / d
            if d_src.is_symlink():
                os.symlink(os.readlink(d_src), d_dst)
            else:
                d_dst.mkdir(parents=True, exist_ok=True)
        for fn in files:
            if op is not None and op.wait_if_paused_or_cancelled():
                return False
            f_src = Path(root_dir) / fn
            f_dst = out_root / fn
            if f_src.is_symlink():
                shutil.copy2(f_src, f_dst, follow_symlinks=False)
            else:
                if not _copy_file_with_op(f_src, f_dst, op):
                    return False
    try:
        shutil.copystat(src, dst)
    except OSError:
        pass
    return True


def _copy_or_move_paste(src, dst, mode, op: OpContext = None) -> bool:
    if op is not None and op.wait_if_paused_or_cancelled():
        return False
    if mode == "move":
        try:
            os.rename(str(src), str(dst))
            if op is not None:
                sz = _measure_path_bytes(dst)
                op.update(done_bytes=op.done_bytes + sz, detail=src.name)
            return True
        except OSError:
            pass
        if src.is_symlink():
            shutil.copy2(src, dst, follow_symlinks=False)
            src.unlink(missing_ok=True)
            return True
        if src.is_dir():
            if not _copy_tree_with_op(src, dst, op):
                return False
            shutil.rmtree(src, ignore_errors=True)
            return True
        if not _copy_file_with_op(src, dst, op):
            return False
        src.unlink(missing_ok=True)
        return True
    if src.is_symlink():
        shutil.copy2(src, dst, follow_symlinks=False)
        return True
    if src.is_dir():
        return _copy_tree_with_op(src, dst, op)
    return _copy_file_with_op(src, dst, op)


def _finish_paste(transfer_id, state):
    PENDING_PASTES.pop(transfer_id, None)
    if state["mode"] == "move":
        try:
            tmp = CLIPBOARD_PATH.with_name(CLIPBOARD_PATH.name + ".tmp")
            tmp.write_text(json.dumps({"paths": [], "mode": "copy"}), encoding="utf-8")
            tmp.replace(CLIPBOARD_PATH)
        except Exception:
            pass
        emit({"event": "clipboardCleared"})
    if state.get("recorded"):
        _push_undo({"type": "paste", "items": state["recorded"]})
    emit({"event": "mutated", "path": str(state["dest"])})
    for parent in state["sourceParents"]:
        if parent != str(state["dest"]):
            emit({"event": "mutated", "path": parent})
    seen = set()
    affected = []
    for p in state.get("affected", []):
        if p not in seen:
            seen.add(p)
            affected.append(p)
    emit({"event": "pasteFinished", "transferId": transfer_id, "dest": str(state["dest"]), "paths": affected})


def _apply_paste_choice(state, task, choice, new_name=""):
    src, dst, mode = task["src"], task["dst"], state["mode"]
    if choice == "skip":
        return
    if choice == "merge":
        if not src.is_dir() or not dst.is_dir() or src.is_symlink() or dst.is_symlink():
            return
        children = [{"src": child, "dst": dst / child.name} for child in sorted(src.iterdir(), key=lambda p: p.name.casefold())]
        if mode == "move":
            children.append({"src": src, "dst": dst, "cleanup": True})
        state["tasks"] = children + state["tasks"]
        state["affected"].append(str(dst))
        return
    if choice == "replace":
        _remove_paste_target(dst)
    elif choice == "keepBoth":
        name = str(new_name or "").strip()
        if name and name not in (".", "..") and "/" not in name and "\\" not in name:
            candidate = dst.with_name(name)
            dst = candidate if not candidate.exists() and not candidate.is_symlink() else _unique_paste_path(candidate)
        else:
            dst = _unique_paste_path(dst)
    _copy_or_move_paste(src, dst, mode, state.get("op"))
    if state.get("op") and state["op"].cancelled:
        return
    state["affected"].append(str(dst))
    if choice != "replace":
        state["recorded"].append({"op": mode, "src": str(src), "dst": str(dst)})


def _advance_paste(transfer_id):
    state = PENDING_PASTES.get(transfer_id)
    if not state:
        return
    op = state.get("op")
    if op is None:
        total_b = sum(_measure_path_bytes(t["src"]) for t in state["tasks"] if not t.get("cleanup"))
        total_n = sum(1 for t in state["tasks"] if not t.get("cleanup"))
        verb = "Moving" if state["mode"] == "move" else "Copying"
        op = OpContext(state["mode"], f"{verb} {total_n} item{'s' if total_n != 1 else ''}…",
                       total_bytes=total_b, total_items=total_n, pausable=True, cancellable=True, dest=str(state["dest"]))
        state["op"] = op
        op.start()
    try:
        while state["tasks"]:
            if op.wait_if_paused_or_cancelled():
                break
            task = state["tasks"].pop(0)
            src, dst = task["src"], task["dst"]
            if task.get("cleanup"):
                try:
                    src.rmdir()
                except OSError:
                    pass
                continue
            if not src.exists() and not src.is_symlink():
                continue
            if state["mode"] == "move" and src.parent == dst.parent:
                continue
            state["sourceParents"].add(str(src.parent))
            op.update(detail=src.name, force=True)
            if not dst.exists() and not dst.is_symlink():
                if not _copy_or_move_paste(src, dst, state["mode"], op):
                    break
                state["recorded"].append({"op": state["mode"], "src": str(src), "dst": str(dst)})
                state["affected"].append(str(dst))
                op.update(done_items=op.done_items + 1)
                continue
            choice = state.get("applyAll")
            if choice:
                _apply_paste_choice(state, task, choice)
                if op.cancelled:
                    break
                op.update(done_items=op.done_items + 1)
                continue
            state["current"] = task
            op.finish()
            state["op"] = None
            emit({
                "event": "pasteConflict",
                "transferId": transfer_id,
                "mode": state["mode"],
                "source": str(src),
                "destination": str(dst),
                "sourceInfo": _paste_info(src),
                "destinationInfo": _paste_info(dst),
                "differences": _paste_differences(src, dst),
                "mergeAllowed": src.is_dir() and dst.is_dir() and not src.is_symlink() and not dst.is_symlink(),
            })
            return
    finally:
        if state.get("op") is op:
            op.finish()
            state["op"] = None
    _finish_paste(transfer_id, state)


def handle_paste(cmd):
    mode = "move" if cmd.get("mode") == "move" else "copy"
    dest = Path(cmd.get("dest", ""))
    if not dest.is_dir():
        emit({"event": "error", "message": f"Destination folder does not exist: {dest}"})
        return
    tasks = []
    dest_real = dest.resolve()
    for path_str in cmd.get("sources", []):
        src = Path(path_str)
        try:
            src_real = src.resolve()
            if src_real == dest_real or (src.is_dir() and os.path.commonpath((str(dest_real), str(src_real))) == str(src_real)):
                continue
        except (OSError, ValueError):
            continue
        tasks.append({"src": src, "dst": dest / src.name})
    transfer_id = str(cmd.get("transferId") or f"{time.time_ns()}-{threading.get_ident()}")
    PENDING_PASTES[transfer_id] = {
        "mode": mode,
        "dest": dest,
        "tasks": tasks,
        "sourceParents": set(),
        "applyAll": None,
        "recorded": [],
        "affected": [],
    }
    _advance_paste(transfer_id)


def handle_resolve_paste(cmd):
    transfer_id = str(cmd.get("transferId", ""))
    state = PENDING_PASTES.get(transfer_id)
    if not state or not state.get("current"):
        return
    task = state.pop("current")
    choice = cmd.get("choice", "skip")
    if choice not in ("replace", "merge", "keepBoth", "skip"):
        choice = "skip"
    if cmd.get("applyAll"):
        state["applyAll"] = choice
    _apply_paste_choice(state, task, choice, cmd.get("newName", ""))
    _advance_paste(transfer_id)


def handle_clipboard_set(cmd):
    """Persist Finder's file clipboard so tabs and separate windows agree."""
    paths = [str(Path(p)) for p in cmd.get("paths", []) if p]
    mode = "move" if cmd.get("mode") == "move" else "copy"
    try:
        CLIPBOARD_PATH.parent.mkdir(parents=True, exist_ok=True)
        tmp = CLIPBOARD_PATH.with_name(CLIPBOARD_PATH.name + ".tmp")
        tmp.write_text(json.dumps({"paths": paths, "mode": mode}), encoding="utf-8")
        tmp.replace(CLIPBOARD_PATH)
        emit({"event": "clipboardSet", "paths": paths, "mode": mode})
    except Exception as e:
        emit({"event": "error", "message": f"Could not save clipboard: {e}"})


def handle_clipboard_get(cmd):
    paths = []
    mode = "copy"
    try:
        data = json.loads(CLIPBOARD_PATH.read_text(encoding="utf-8"))
        paths = [str(p) for p in data.get("paths", []) if p]
        mode = "move" if data.get("mode") == "move" else "copy"
    except (FileNotFoundError, json.JSONDecodeError, OSError):
        pass
    # Preserve the destination requested before navigation changes again.
    emit({"event": "clipboard", "paths": paths, "mode": mode,
          "dest": cmd.get("dest", "")})


def handle_set_tag(cmd):
    paths = cmd.get("paths", [])
    tag = cmd.get("tag", "")
    toggle = bool(cmd.get("toggle", True))
    meta = load_meta()
    for ps in paths:
        cur = read_tags(ps, meta)
        if toggle:
            if tag in cur:
                cur = [t for t in cur if t != tag]
            else:
                cur.append(tag)
        else:
            cur = [tag] if tag else []
        write_tags(ps, cur)
    parent = str(Path(paths[0]).parent) if paths else ""
    emit({"event": "mutated", "path": parent})


def handle_set_folder_color(cmd):
    paths = cmd.get("paths", [])
    color = cmd.get("color", "")
    meta = load_meta()
    for ps in paths:
        if color:
            meta.setdefault("folderColors", {})[ps] = color
        else:
            meta.get("folderColors", {}).pop(ps, None)
    save_meta(meta)
    parent = str(Path(paths[0]).parent) if paths else ""
    emit({"event": "mutated", "path": parent})


def handle_preview_text(cmd):
    path_str = cmd.get("path", "")
    req_id = cmd.get("reqId", "")
    p = Path(path_str)
    text = ""
    if p.is_file():
        try:
            with open(p, "r", encoding="utf-8", errors="replace") as f:
                text = f.read(32768)
        except Exception as e:
            text = f"Unable to preview file: {e}"
    emit({"event": "previewText", "reqId": req_id, "path": path_str, "text": text})


def default_config():
    return {
        "viewMode": "icon",
        "sortBy": "name",
        "sortAsc": True,
        "showHidden": False,
        "showPathBar": False,
        "showStatusBar": True,
        "showPreview": False,
        "showTabBar": False,
        "sidebarCollapsed": False,
        "iconScale": 80,
        "themeMode": "auto",
        "lastPath": str(HOME),
        "lastTabs": [],
        "activeTabIndex": 0,
    }


def load_config():
    with CONFIG_LOCK:
        cfg = default_config()
        if CONFIG_PATH.exists():
            try:
                loaded = json.loads(CONFIG_PATH.read_text(encoding="utf-8"))
                if isinstance(loaded, dict):
                    cfg.update(loaded)
            except Exception:
                pass
        return cfg


def save_config(cfg):
    with CONFIG_LOCK:
        try:
            CONFIG_PATH.write_text(json.dumps(cfg, indent=2), encoding="utf-8")
        except Exception:
            pass


def handle_get_config(cmd):
    cfg = load_config()
    emit({"event": "config", "config": cfg})


def handle_save_config(cmd):
    incoming = cmd.get("config", {})
    if isinstance(incoming, dict):
        cfg = load_config()
        cfg.update(incoming)
        save_config(cfg)


DESKTOP_FILE = Path.home() / ".local" / "share" / "applications" / "finder.desktop"
LAUNCHER_SCRIPT = Path(__file__).resolve().parent / "finder-launch"


def get_default_file_manager():
    try:
        res = subprocess.run(
            ["xdg-mime", "query", "default", "inode/directory"],
            capture_output=True, text=True, timeout=3, start_new_session=True,
        )
        cur = (res.stdout or "").strip()
        return cur == "finder.desktop", cur
    except Exception:
        return False, ""


def handle_get_default_file_manager(_cmd):
    is_def, cur = get_default_file_manager()
    emit({"event": "defaultFileManager", "isDefault": is_def, "current": cur})


def handle_set_default_file_manager(_cmd):
    DESKTOP_FILE.parent.mkdir(parents=True, exist_ok=True)
    exec_cmd = f'"{LAUNCHER_SCRIPT}" %u' if LAUNCHER_SCRIPT.exists() else f'qs -p "{Path(__file__).resolve().parent.parent / "Finder.qml"}"'
    desktop_content = (
        "[Desktop Entry]\n"
        "Version=1.0\n"
        "Type=Application\n"
        "Name=Finder\n"
        "GenericName=File Manager\n"
        "Comment=Browse files, folders, and archives\n"
        f"Exec={exec_cmd}\n"
        "Icon=system-file-manager\n"
        "Terminal=false\n"
        "MimeType=inode/directory;\n"
        "Categories=System;FileManager;Utility;\n"
        "Keywords=files;folders;directory;finder;\n"
        "StartupNotify=true\n"
    )
    DESKTOP_FILE.write_text(desktop_content, encoding="utf-8")
    try:
        subprocess.run(
            ["xdg-mime", "default", "finder.desktop", "inode/directory"],
            check=True, capture_output=True, text=True, timeout=5, start_new_session=True,
        )
        subprocess.run(
            ["update-desktop-database", str(DESKTOP_FILE.parent)],
            capture_output=True, text=True, timeout=5, start_new_session=True,
        )
    except Exception as e:
        emit({"event": "error", "message": f"Failed to set default file manager: {e}"})
        return
    is_def, cur = get_default_file_manager()
    emit({"event": "defaultFileManager", "isDefault": is_def, "current": cur})
    emit({"event": "busyDone", "label": "Finder is now the default file manager"})


def handle_picker_result(cmd):
    out_file = cmd.get("outFile", "")
    paths = cmd.get("paths", [])
    cancelled = bool(cmd.get("cancelled", False))
    payload = "" if cancelled else "\n".join(str(p) for p in paths)
    if out_file:
        try:
            Path(out_file).write_text(payload, encoding="utf-8")
        except Exception:
            pass
    emit({"event": "pickerSaved"})


def handle_create_clean_zip(cmd):
    paths = [Path(p) for p in cmd.get("paths", []) if Path(p).exists()]
    if not paths:
        return
    parent = paths[0].parent
    base_name = paths[0].stem if len(paths) == 1 else "Archive"
    out_file = parent / f"{base_name}.zip"
    i = 2
    while out_file.exists():
        out_file = parent / f"{base_name} {i}.zip"
        i += 1
    junk_names = {".DS_Store", "__MACOSX", "Thumbs.db", "desktop.ini", ".Spotlight-V100", ".Trashes", ".git", "__pycache__"}
    emit({"event": "busy", "label": f"Creating clean ZIP {out_file.name}…"})
    try:
        with zipfile.ZipFile(out_file, "w", zipfile.ZIP_DEFLATED, compresslevel=6) as zf:
            for p in paths:
                if p.is_dir():
                    for root_dir, dirs, files in os.walk(p):
                        dirs[:] = [d for d in dirs if d not in junk_names and not d.startswith("._")]
                        for fn in files:
                            if fn in junk_names or fn.startswith("._"):
                                continue
                            fp = Path(root_dir) / fn
                            zf.write(fp, fp.relative_to(parent))
                else:
                    if p.name not in junk_names and not p.name.startswith("._"):
                        zf.write(p, p.name)
        emit({"event": "mutated", "path": str(parent), "select": str(out_file)})
        emit({"event": "busyDone", "label": f"Created {out_file.name}"})
    except Exception as e:
        emit({"event": "error", "message": f"Clean ZIP failed: {e}"})
    finally:
        emit({"event": "busyDone"})


def handle_touch(cmd):
    paths = cmd.get("paths", [])
    parent = ""
    count = 0
    for ps in paths:
        p = Path(ps)
        if p.exists():
            parent = str(p.parent)
            try:
                os.utime(p, None)
                count += 1
            except OSError as e:
                emit({"event": "error", "message": f"Touch failed: {e}"})
                return
    if parent:
        emit({"event": "mutated", "path": parent})
        emit({"event": "busyDone", "label": f"Touched {count} item{'s' if count != 1 else ''}"})


def handle_hashes(cmd):
    ps = cmd.get("path", "")
    p = Path(ps)
    if not p.is_file():
        emit({"event": "error", "message": "Hashes can only be computed for files."})
        return
    emit({"event": "busy", "label": f"Computing hashes for {p.name}…"})
    try:
        h_md5 = hashlib.md5()
        h_sha1 = hashlib.sha1()
        h_sha256 = hashlib.sha256()
        h_sha512 = hashlib.sha512()
        with open(p, "rb") as f:
            while True:
                chunk = f.read(1048576)
                if not chunk:
                    break
                h_md5.update(chunk)
                h_sha1.update(chunk)
                h_sha256.update(chunk)
                h_sha512.update(chunk)
        lines = [
            {"label": "File", "value": p.name},
            {"label": "Size", "value": format_size(p.stat().st_size)},
            {"label": "MD5", "value": h_md5.hexdigest(), "copyable": True},
            {"label": "SHA-1", "value": h_sha1.hexdigest(), "copyable": True},
            {"label": "SHA-256", "value": h_sha256.hexdigest(), "copyable": True},
            {"label": "SHA-512", "value": h_sha512.hexdigest(), "copyable": True},
        ]
        emit({"event": "infoModalResult", "title": "File Hashes", "path": ps, "lines": lines})
    except Exception as e:
        emit({"event": "error", "message": f"Hash computation failed: {e}"})
    finally:
        emit({"event": "busyDone"})


def handle_signing_info(cmd):
    ps = cmd.get("path", "")
    p = Path(ps)
    if not p.exists():
        return
    record_recent(str(p))
    lines = [{"label": "Path", "value": ps}]
    try:
        st = p.lstat()
        lines.append({"label": "Permissions", "value": stat.filemode(st.st_mode)})
        try:
            import pwd, grp
            lines.append({"label": "Owner", "value": f"{pwd.getpwuid(st.st_uid).pw_name}:{grp.getgrgid(st.st_gid).gr_name}"})
        except Exception:
            lines.append({"label": "Owner UID:GID", "value": f"{st.st_uid}:{st.st_gid}"})
    except OSError:
        pass

    if shutil.which("file"):
        try:
            r = subprocess.run(["file", "-b", ps], capture_output=True, text=True, timeout=3)
            if r.returncode == 0 and r.stdout.strip():
                lines.append({"label": "Format", "value": r.stdout.strip()})
        except Exception:
            pass

    # Check GPG signature if .sig / .asc sidecar exists
    sig_status = "No detached GPG/codesign signature found"
    for ext in (".sig", ".asc"):
        sig_p = Path(ps + ext)
        if sig_p.is_file() and shutil.which("gpg"):
            try:
                r = subprocess.run(["gpg", "--verify", str(sig_p), ps], capture_output=True, text=True, timeout=5)
                sig_status = (r.stderr or r.stdout or "").strip() or ("Valid GPG signature" if r.returncode == 0 else "Invalid GPG signature")
            except Exception as e:
                sig_status = str(e)
            break
    if p.suffix.lower() == ".deb" and shutil.which("dpkg-sig"):
        try:
            r = subprocess.run(["dpkg-sig", "--verify", ps], capture_output=True, text=True, timeout=5)
            sig_status = (r.stdout or r.stderr or "").strip() or sig_status
        except Exception:
            pass
    lines.append({"label": "Signature", "value": sig_status})
    if p.is_file():
        try:
            h = hashlib.sha256()
            with open(p, "rb") as f:
                while chunk := f.read(1048576):
                    h.update(chunk)
            lines.append({"label": "SHA-256", "value": h.hexdigest(), "copyable": True})
        except Exception:
            pass
    emit({"event": "infoModalResult", "title": "Signing Info", "path": ps, "lines": lines})


def handle_file_info(cmd):
    ps = cmd.get("path", "")
    p = Path(ps)
    if not p.exists():
        return
    record_recent(str(p))
    lines = [{"label": "Name", "value": p.name}, {"label": "Path", "value": ps, "copyable": True}]
    try:
        st = p.lstat()
        lines.append({"label": "Kind", "value": kind_for(p, p.is_dir())})
        lines.append({"label": "Size", "value": f"{st.st_size:,} bytes ({format_size(st.st_size)})"})
        lines.append({"label": "Permissions", "value": f"{stat.filemode(st.st_mode)} ({oct(stat.S_IMODE(st.st_mode))})"})
        lines.append({"label": "Inode / Links", "value": f"{st.st_ino} ({st.st_nlink} link{'s' if st.st_nlink != 1 else ''})"})
        if stat.S_ISLNK(st.st_mode):
            lines.append({"label": "Symlink Target", "value": os.readlink(ps), "copyable": True})
    except OSError:
        pass
    mime, _ = mimetypes.guess_type(ps)
    if mime:
        lines.append({"label": "MIME Type", "value": mime})
    if shutil.which("file"):
        try:
            r = subprocess.run(["file", "-b", ps], capture_output=True, text=True, timeout=3)
            if r.returncode == 0 and r.stdout.strip():
                lines.append({"label": "Magic / Type", "value": r.stdout.strip()})
        except Exception:
            pass
    emit({"event": "infoModalResult", "title": "File Info", "path": ps, "lines": lines})


def handle_duplicate_as_mp4(cmd):
    ps = cmd.get("path", "")
    p = Path(ps)
    if not p.is_file():
        return
    if not shutil.which("ffmpeg"):
        emit({"event": "error", "message": "ffmpeg is not installed on this system"})
        return
    out = p.parent / f"{p.stem}.mp4"
    i = 2
    while out.exists():
        out = p.parent / f"{p.stem} {i}.mp4"
        i += 1
    emit({"event": "busy", "label": f"Converting {p.name} to MP4…"})
    try:
        res = subprocess.run(
            ["ffmpeg", "-y", "-i", str(p), "-c:v", "libx264", "-preset", "fast", "-crf", "22", "-c:a", "aac", str(out)],
            stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=300,
        )
        if res.returncode != 0:
            emit({"event": "error", "message": res.stderr.splitlines()[-1] if res.stderr else "MP4 conversion failed"})
            return
        emit({"event": "mutated", "path": str(p.parent), "select": str(out)})
        emit({"event": "busyDone", "label": f"Created {out.name}"})
    except Exception as e:
        emit({"event": "error", "message": f"MP4 conversion failed: {e}"})
    finally:
        emit({"event": "busyDone"})


def _detect_hfs_tool():
    for tool in ("zstd", "btrfs", "pigz", "gzip", "zip"):
        if shutil.which(tool):
            return tool
    return "zip"


def handle_hfs_compress(cmd):
    paths = [Path(p) for p in cmd.get("paths", []) if Path(p).exists()]
    if not paths:
        return
    tool = _detect_hfs_tool()
    parent = paths[0].parent
    emit({"event": "busy", "label": f"Compressing with {tool}…"})
    try:
        if tool == "btrfs" and len(paths) == 1:
            subprocess.run(["btrfs", "filesystem", "defragment", "-r", "-czstd", str(paths[0])], capture_output=True, timeout=60)
            emit({"event": "busyDone", "label": f"Compressed {paths[0].name} using btrfs (zstd)"})
            return
        if tool == "zstd" and len(paths) == 1 and paths[0].is_file():
            out = parent / f"{paths[0].name}.zst"
            i = 2
            while out.exists():
                out = parent / f"{paths[0].name}.{i}.zst"
                i += 1
            res = subprocess.run(["zstd", "-q", "-f", str(paths[0]), "-o", str(out)], capture_output=True, text=True, timeout=120)
            if res.returncode == 0:
                emit({"event": "mutated", "path": str(parent), "select": str(out)})
                emit({"event": "busyDone", "label": f"Created {out.name}"})
                return
        # Fallback: tar.zst / zip
        out = parent / f"{paths[0].stem}.tar.zst" if tool == "zstd" else parent / f"{paths[0].stem}.zip"
        i = 2
        while out.exists():
            out = parent / (f"{paths[0].stem} {i}.tar.zst" if tool == "zstd" else f"{paths[0].stem} {i}.zip")
            i += 1
        if tool == "zstd":
            res = subprocess.run(["tar", "--zstd", "-cf", str(out)] + [p.name for p in paths], cwd=str(parent), capture_output=True, text=True, timeout=120)
            if res.returncode != 0:
                emit({"event": "error", "message": res.stderr.strip() or "zstd compression failed"})
                return
        else:
            with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
                for p in paths:
                    if p.is_dir():
                        for rd, _, files in os.walk(p):
                            for fn in files:
                                fp = Path(rd) / fn
                                zf.write(fp, fp.relative_to(parent))
                    else:
                        zf.write(p, p.name)
        emit({"event": "mutated", "path": str(parent), "select": str(out)})
        emit({"event": "busyDone", "label": f"Compressed using {tool}"})
    except Exception as e:
        emit({"event": "error", "message": f"Compression failed: {e}"})
    finally:
        emit({"event": "busyDone"})


def handle_new_file_from_clipboard(cmd):
    dest_str = cmd.get("dest", "")
    dest = Path(dest_str) if dest_str else HOME
    if not dest.is_dir():
        emit({"event": "error", "message": "Cannot create file in this location"})
        return
    if not shutil.which("wl-paste"):
        emit({"event": "error", "message": "wl-paste is not installed"})
        return
    try:
        types_res = subprocess.run(["wl-paste", "--list-types"], capture_output=True, text=True, timeout=2)
        types = set(types_res.stdout.splitlines()) if types_res.returncode == 0 else set()
        if "image/png" in types:
            out = dest / "Clipboard Image.png"
            i = 2
            while out.exists():
                out = dest / f"Clipboard Image {i}.png"
                i += 1
            raw = subprocess.run(["wl-paste", "--type", "image/png"], capture_output=True, timeout=4)
            if raw.returncode == 0 and raw.stdout:
                out.write_bytes(raw.stdout)
                emit({"event": "mutated", "path": str(dest), "select": str(out)})
                emit({"event": "busyDone", "label": f"Created {out.name}"})
                return
        txt_res = subprocess.run(["wl-paste", "--no-newline"], capture_output=True, text=True, timeout=2)
        if txt_res.returncode == 0 and txt_res.stdout:
            out = dest / "Clipboard.txt"
            i = 2
            while out.exists():
                out = dest / f"Clipboard {i}.txt"
                i += 1
            out.write_text(txt_res.stdout, encoding="utf-8")
            emit({"event": "mutated", "path": str(dest), "select": str(out)})
            emit({"event": "busyDone", "label": f"Created {out.name}"})
        else:
            emit({"event": "error", "message": "Clipboard is empty"})
    except Exception as e:
        emit({"event": "error", "message": f"Clipboard read failed: {e}"})


def handle_time_machine(cmd):
    ps = cmd.get("path", "")
    p = Path(ps)
    lines = [{"label": "Target", "value": ps}]
    found_snaps = []
    # Check common snapshot locations (btrfs /.snapshots, /home/.snapshots, /timeshift/snapshots)
    for snap_root in (Path("/.snapshots"), Path("/home/.snapshots"), Path("/timeshift/snapshots")):
        if snap_root.is_dir():
            try:
                for entry in sorted(snap_root.iterdir(), reverse=True)[:10]:
                    # Check relative path inside snapshot
                    rel = ps.lstrip("/")
                    cand = entry / "snapshot" / rel
                    if not cand.exists():
                        cand = entry / rel
                    if cand.exists():
                        found_snaps.append(str(cand))
            except OSError:
                pass
    if found_snaps:
        for idx, sp in enumerate(found_snaps[:8]):
            lines.append({"label": f"Snapshot {idx + 1}", "value": sp, "copyable": True})
    else:
        lines.append({"label": "Snapshots", "value": "No local Time Machine / Btrfs snapshots found for this path."})
    emit({"event": "infoModalResult", "title": "Time Machine Snapshots", "path": ps, "lines": lines})


def _unique_convert_path(parent: Path, stem: str, ext: str) -> Path:
    out = parent / f"{stem}{ext}"
    i = 2
    while out.exists() or out.is_symlink():
        out = parent / f"{stem} {i}{ext}"
        i += 1
    return out


_AUDIO_FFMPEG_ARGS = {
    "mp3": ["-vn", "-c:a", "libmp3lame", "-q:a", "2"],
    "wav": ["-vn", "-c:a", "pcm_s16le"],
    "flac": ["-vn", "-c:a", "flac"],
    "ogg": ["-vn", "-c:a", "libvorbis", "-q:a", "5"],
    "m4a": ["-vn", "-c:a", "aac", "-b:a", "192k"],
}

_VIDEO_FFMPEG_ARGS = {
    "mp4": ["-c:v", "libx264", "-preset", "medium", "-crf", "22", "-c:a", "aac", "-b:a", "192k"],
    "mkv": ["-c:v", "libx264", "-preset", "medium", "-crf", "22", "-c:a", "aac", "-b:a", "192k"],
    "mov": ["-c:v", "libx264", "-preset", "medium", "-crf", "22", "-c:a", "aac", "-b:a", "192k"],
    "webm": ["-c:v", "libvpx-vp9", "-crf", "30", "-b:v", "0", "-c:a", "libopus"],
    "gif": ["-vf", "fps=15,scale=640:-1:flags=lanczos", "-loop", "0"],
}


def _convert_single_item(p: Path, target_fmt: str) -> str:
    src_ext = p.suffix.lower()
    fmt = target_fmt.lower().lstrip(".")
    out_ext = ".jpg" if fmt in ("jpg", "jpeg") else f".{fmt}"

    if src_ext in IMAGE_EXTS:
        if fmt == "pdf":
            from PIL import Image
            out = _unique_convert_path(p.parent, p.stem, ".pdf")
            with Image.open(p) as im:
                im.convert("RGB").save(out, "PDF")
            return str(out)
        if fmt in ("png", "jpg", "jpeg", "webp", "bmp", "gif", "ico"):
            out = _unique_convert_path(p.parent, p.stem, out_ext)
            if src_ext == ".svg":
                tool = shutil.which("magick") or shutil.which("convert")
                if not tool:
                    raise RuntimeError("ImageMagick is required to convert SVG files")
                subprocess.run([tool, str(p), str(out)], check=True, capture_output=True)
                return str(out)
            from PIL import Image
            with Image.open(p) as im:
                if fmt in ("jpg", "jpeg"):
                    im.convert("RGB").save(out, "JPEG", quality=92)
                elif fmt == "webp":
                    im.save(out, "WEBP", quality=90)
                elif fmt == "ico":
                    im.convert("RGBA").save(out, "ICO", sizes=[(256, 256), (128, 128), (64, 64), (32, 32), (16, 16)])
                elif fmt == "bmp":
                    im.convert("RGB").save(out, "BMP")
                elif fmt == "gif":
                    im.convert("RGBA").save(out, "GIF")
                else:
                    im.save(out, "PNG")
            return str(out)

    if src_ext in AUDIO_EXTS or src_ext in VIDEO_EXTS:
        ffmpeg = shutil.which("ffmpeg")
        if not ffmpeg:
            raise RuntimeError("ffmpeg is required for audio/video conversion")
        ff_args = _AUDIO_FFMPEG_ARGS.get(fmt) or (_VIDEO_FFMPEG_ARGS.get(fmt) if src_ext in VIDEO_EXTS else None)
        if ff_args is not None:
            out = _unique_convert_path(p.parent, p.stem, out_ext)
            subprocess.run([ffmpeg, "-y", "-i", str(p), *ff_args, str(out)], check=True, capture_output=True)
            return str(out)

    if src_ext == ".pdf" and fmt in ("png", "jpg", "jpeg"):
        pdftoppm = shutil.which("pdftoppm")
        if not pdftoppm:
            raise RuntimeError("pdftoppm is required to convert PDF pages to images")
        with tempfile.TemporaryDirectory() as tmpdir:
            prefix = Path(tmpdir) / "page"
            flag = "-png" if fmt == "png" else "-jpeg"
            cmd = [pdftoppm, flag, "-r", "150"]
            if fmt in ("jpg", "jpeg"):
                cmd += ["-jpegopt", "quality=92"]
            cmd += [str(p), str(prefix)]
            subprocess.run(cmd, check=True, capture_output=True)
            pages = sorted(Path(tmpdir).glob(f"page*{out_ext}"))
            if not pages:
                raise RuntimeError("No pages rendered from PDF")
            last_out = ""
            if len(pages) == 1:
                out = _unique_convert_path(p.parent, p.stem, out_ext)
                shutil.move(str(pages[0]), str(out))
                last_out = str(out)
            else:
                for idx, pg in enumerate(pages, start=1):
                    out = _unique_convert_path(p.parent, f"{p.stem} - Page {idx}", out_ext)
                    shutil.move(str(pg), str(out))
                    last_out = str(out)
            return last_out

    if src_ext in DOC_EXTS and fmt in ("pdf", "docx", "odt", "txt"):
        lo = shutil.which("libreoffice") or shutil.which("soffice")
        if not lo:
            raise RuntimeError("LibreOffice is required to convert documents")
        with tempfile.TemporaryDirectory() as tmpdir:
            subprocess.run(
                [lo, "--headless", "--convert-to", fmt, "--outdir", tmpdir, str(p)],
                check=True, capture_output=True
            )
            generated = Path(tmpdir) / f"{p.stem}{out_ext}"
            if not generated.exists():
                candidates = list(Path(tmpdir).glob(f"*{out_ext}"))
                if not candidates:
                    raise RuntimeError(f"LibreOffice did not produce a .{fmt} file")
                generated = candidates[0]
            out = _unique_convert_path(p.parent, p.stem, out_ext)
            shutil.move(str(generated), str(out))
            return str(out)

    raise RuntimeError(f"Unsupported conversion: {src_ext or p.name} -> .{fmt}")


def _run_convert_task(paths, parent, target_fmt):
    fmt = target_fmt.lower().lstrip(".")
    emit({"event": "busy", "label": f"Converting {len(paths)} item{'s' if len(paths) != 1 else ''} to {fmt.upper()}…"})
    last_out = ""
    errors = []
    for p in paths:
        if not p.is_file():
            continue
        try:
            res = _convert_single_item(p, fmt)
            if res:
                last_out = res
        except subprocess.CalledProcessError as e:
            msg = e.stderr.decode("utf-8", "replace").strip().splitlines()
            errors.append(msg[-1] if msg else str(e))
        except Exception as e:
            errors.append(str(e))
    if last_out:
        emit({"event": "mutated", "path": parent, "select": last_out})
        emit({"event": "busyDone", "label": f"Converted to {fmt.upper()}"})
    elif errors:
        emit({"event": "busyDone", "label": ""})
        emit({"event": "error", "message": f"Convert failed: {errors[0]}"})
    else:
        emit({"event": "busyDone", "label": ""})
        emit({"event": "error", "message": f"No convertible files selected for {fmt.upper()}"})


def handle_quick_action(cmd):
    action = cmd.get("action", "")
    paths = [Path(p) for p in cmd.get("paths", []) if Path(p).exists()]
    if not paths:
        return
    parent = str(paths[0].parent)
    if action in ("toPng", "toJpg") or action.startswith("convertTo:"):
        fmt = "png" if action == "toPng" else ("jpg" if action == "toJpg" else action.split(":", 1)[1])
        threading.Thread(target=_run_convert_task, args=(paths, parent, fmt), daemon=True).start()
        return
    if action in ("rotateLeft", "rotateRight"):
        try:
            from PIL import Image
            angle = 90 if action == "rotateLeft" else -90
            for p in paths:
                if p.suffix.lower() in IMAGE_EXTS and p.suffix.lower() != ".svg":
                    with Image.open(p) as im:
                        im.rotate(angle, expand=True).save(p)
            emit({"event": "mutated", "path": parent})
            emit({"event": "busyDone", "label": "Rotated image"})
        except Exception as e:
            emit({"event": "error", "message": f"Rotate failed: {e}"})
    elif action == "createPdf":
        try:
            from PIL import Image
            imgs = []
            for p in paths:
                if p.suffix.lower() in IMAGE_EXTS and p.suffix.lower() != ".svg":
                    imgs.append(Image.open(p).convert("RGB"))
            if not imgs:
                emit({"event": "error", "message": "Select image files to create a PDF"})
                return
            out = paths[0].parent / f"{paths[0].stem}.pdf"
            i = 2
            while out.exists():
                out = paths[0].parent / f"{paths[0].stem} {i}.pdf"
                i += 1
            imgs[0].save(out, save_all=True, append_images=imgs[1:])
            emit({"event": "mutated", "path": parent, "select": str(out)})
            emit({"event": "busyDone", "label": f"Created {out.name}"})
        except Exception as e:
            emit({"event": "error", "message": f"Create PDF failed: {e}"})
    elif action in ("toPng", "toJpg"):
        try:
            from PIL import Image
            ext = ".png" if action == "toPng" else ".jpg"
            last_out = ""
            for p in paths:
                if p.suffix.lower() in IMAGE_EXTS and p.suffix.lower() != ".svg":
                    out = p.parent / f"{p.stem}{ext}"
                    i = 2
                    while out.exists():
                        out = p.parent / f"{p.stem} {i}{ext}"
                        i += 1
                    with Image.open(p) as im:
                        if ext == ".jpg":
                            im.convert("RGB").save(out, "JPEG", quality=92)
                        else:
                            im.save(out, "PNG")
                    last_out = str(out)
            if last_out:
                emit({"event": "mutated", "path": parent, "select": last_out})
                emit({"event": "busyDone", "label": f"Converted to {ext.upper().lstrip('.')}"})
        except Exception as e:
            emit({"event": "error", "message": f"Convert failed: {e}"})
    elif action == "toggleExec":
        for p in paths:
            if p.is_file():
                mode = p.stat().st_mode
                is_exec = bool(mode & stat.S_IXUSR)
                p.chmod(mode & ~0o111 if is_exec else mode | 0o755)
        emit({"event": "mutated", "path": parent})
        emit({"event": "busyDone", "label": "Updated executable permission"})
    elif action == "folderSize":
        total_bytes = 0
        total_files = 0
        for p in paths:
            if p.is_file():
                total_bytes += p.stat().st_size
                total_files += 1
            elif p.is_dir():
                for rd, _, files in os.walk(p):
                    for fn in files:
                        try:
                            total_bytes += (Path(rd) / fn).stat().st_size
                            total_files += 1
                        except OSError:
                            pass
        emit({
            "event": "infoModalResult",
            "title": "Folder Size",
            "path": str(paths[0]),
            "lines": [
                {"label": "Items", "value": f"{total_files:,} files"},
                {"label": "Total Size", "value": f"{total_bytes:,} bytes ({format_size(total_bytes)})"},
            ],
        })


def handle_restore_trash(cmd):
    paths = cmd.get("paths", [])
    for ps in paths:
        p = Path(ps)
        if not p.exists():
            continue
        info_file = TRASH_INFO / f"{p.name}.trashinfo"
        orig_path = None
        if info_file.is_file():
            try:
                for line in info_file.read_text(encoding="utf-8", errors="ignore").splitlines():
                    if line.startswith("Path="):
                        orig_path = Path(unquote(line[5:].strip()))
                        break
            except Exception:
                pass
        if orig_path and orig_path.parent.is_dir():
            dst = orig_path
            if dst.exists():
                dst = orig_path.parent / f"{orig_path.stem} restored{orig_path.suffix}"
            shutil.move(str(p), str(dst))
            info_file.unlink(missing_ok=True)
    emit({"event": "mutated", "path": "finder://trash"})


def handle_delete_permanently(cmd):
    paths = cmd.get("paths", [])
    parent = ""
    for ps in paths:
        p = Path(ps)
        if not p.exists() and not p.is_symlink():
            continue
        parent = str(p.parent)
        if p.is_dir() and not p.is_symlink():
            shutil.rmtree(p, ignore_errors=True)
        else:
            p.unlink(missing_ok=True)
        info_file = TRASH_INFO / f"{p.name}.trashinfo"
        info_file.unlink(missing_ok=True)
    emit({"event": "mutated", "path": parent or "finder://trash"})


def handle_undo(_cmd):
    if not UNDO_STACK:
        return
    entry = UNDO_STACK.pop()
    kind = entry.get("type")
    parents = set()
    select_path = ""
    if kind == "created":
        trashed = []
        for ps in reversed(entry.get("paths", [])):
            p = Path(ps)
            if p.exists() or p.is_symlink():
                parents.add(str(p.parent))
                rec = _trash_one_recorded(ps)
                if rec:
                    trashed.append(rec)
        entry["trashed"] = list(reversed(trashed))
        REDO_STACK.append(entry)
    elif kind == "rename":
        for old_str, new_str in reversed(entry.get("pairs", [])):
            old_p, new_p = Path(old_str), Path(new_str)
            if (new_p.exists() or new_p.is_symlink()) and not old_p.exists() and not old_p.is_symlink():
                new_p.rename(old_p)
                _migrate_meta_path(new_p, old_p)
                parents.add(str(old_p.parent))
                select_path = str(old_p)
        REDO_STACK.append(entry)
    elif kind == "trash":
        restored = []
        for rec in reversed(entry.get("items", [])):
            dst = _restore_one_recorded(rec)
            if dst:
                restored.append(dst)
                parents.add(str(Path(dst).parent))
                select_path = dst
        entry["restored"] = list(reversed(restored))
        REDO_STACK.append(entry)
    elif kind == "paste":
        for item in reversed(entry.get("items", [])):
            op = item.get("op")
            src, dst = Path(item.get("src", "")), Path(item.get("dst", ""))
            if op == "move":
                if (dst.exists() or dst.is_symlink()) and not src.exists() and not src.is_symlink():
                    src.parent.mkdir(parents=True, exist_ok=True)
                    shutil.move(str(dst), str(src))
                    _migrate_meta_path(dst, src)
                    parents.add(str(src.parent))
                    parents.add(str(dst.parent))
                    select_path = str(src)
            elif op == "copy":
                if dst.exists() or dst.is_symlink():
                    parents.add(str(dst.parent))
                    rec = _trash_one_recorded(str(dst))
                    if rec:
                        item["trashed"] = rec
        REDO_STACK.append(entry)
    for d in parents:
        emit({"event": "mutated", "path": d, "select": select_path})


def handle_redo(_cmd):
    if not REDO_STACK:
        return
    entry = REDO_STACK.pop()
    kind = entry.get("type")
    parents = set()
    select_path = ""
    if kind == "created":
        for rec in entry.get("trashed", []):
            dst = _restore_one_recorded(rec)
            if dst:
                parents.add(str(Path(dst).parent))
                select_path = dst
        UNDO_STACK.append(entry)
    elif kind == "rename":
        for old_str, new_str in entry.get("pairs", []):
            old_p, new_p = Path(old_str), Path(new_str)
            if (old_p.exists() or old_p.is_symlink()) and not new_p.exists() and not new_p.is_symlink():
                old_p.rename(new_p)
                _migrate_meta_path(old_p, new_p)
                parents.add(str(new_p.parent))
                select_path = str(new_p)
        UNDO_STACK.append(entry)
    elif kind == "trash":
        trashed = []
        for ps in entry.get("restored", []):
            p = Path(ps)
            if p.exists() or p.is_symlink():
                parents.add(str(p.parent))
                rec = _trash_one_recorded(ps)
                if rec:
                    trashed.append(rec)
        if trashed:
            entry["items"] = trashed
        UNDO_STACK.append(entry)
    elif kind == "paste":
        for item in entry.get("items", []):
            op = item.get("op")
            src, dst = Path(item.get("src", "")), Path(item.get("dst", ""))
            if op == "move":
                if (src.exists() or src.is_symlink()) and not dst.exists() and not dst.is_symlink():
                    dst.parent.mkdir(parents=True, exist_ok=True)
                    shutil.move(str(src), str(dst))
                    _migrate_meta_path(src, dst)
                    parents.add(str(src.parent))
                    parents.add(str(dst.parent))
                    select_path = str(dst)
            elif op == "copy":
                rec = item.get("trashed")
                if rec:
                    restored = _restore_one_recorded(rec)
                    if restored:
                        parents.add(str(Path(restored).parent))
                        select_path = restored
        UNDO_STACK.append(entry)
    for d in parents:
        emit({"event": "mutated", "path": d, "select": select_path})


def main():
    bg_threads = []
    def run_bg(fn, c):
        t = threading.Thread(target=fn, args=(c,), daemon=True)
        t.start()
        bg_threads.append(t)

    for raw in sys.stdin:
        line = raw.strip()
        if not line:
            continue
        try:
            cmd = json.loads(line)
        except Exception:
            continue
        op = cmd.get("op", "")
        try:
            if op == "sidebar":
                handle_sidebar(cmd)
            elif op == "list":
                handle_list(cmd)
            elif op == "open":
                handle_open(cmd)
            elif op == "listApps":
                handle_list_apps(cmd)
            elif op == "openWith":
                handle_open_with(cmd)
            elif op == "compress":
                run_bg(handle_compress, cmd)
            elif op == "extract":
                run_bg(handle_extract, cmd)
            elif op == "mkdir":
                handle_mkdir(cmd)
            elif op == "rename":
                handle_rename(cmd)
            elif op == "bulkRename":
                handle_bulk_rename(cmd)
            elif op == "duplicate":
                handle_duplicate(cmd)
            elif op == "makeAlias":
                handle_make_alias(cmd)
            elif op == "createCleanZip":
                run_bg(handle_create_clean_zip, cmd)
            elif op == "touch":
                handle_touch(cmd)
            elif op == "hashes":
                run_bg(handle_hashes, cmd)
            elif op == "signingInfo":
                run_bg(handle_signing_info, cmd)
            elif op == "fileInfo":
                run_bg(handle_file_info, cmd)
            elif op == "duplicateAsMp4":
                run_bg(handle_duplicate_as_mp4, cmd)
            elif op == "hfsCompress":
                run_bg(handle_hfs_compress, cmd)
            elif op == "newFileFromClipboard":
                handle_new_file_from_clipboard(cmd)
            elif op == "timeMachine":
                run_bg(handle_time_machine, cmd)
            elif op == "quickAction":
                run_bg(handle_quick_action, cmd)
            elif op == "restoreTrash":
                handle_restore_trash(cmd)
            elif op == "deletePermanently":
                handle_delete_permanently(cmd)
            elif op == "trash":
                run_bg(handle_trash, cmd)
            elif op == "emptyTrash":
                handle_empty_trash(cmd)
            elif op == "paste":
                run_bg(handle_paste, cmd)
            elif op == "resolvePaste":
                run_bg(handle_resolve_paste, cmd)
            elif op == "opsGet":
                handle_ops_get(cmd)
            elif op == "opPause":
                handle_op_pause(cmd)
            elif op == "opCancel":
                handle_op_cancel(cmd)
            elif op == "checkDir":
                handle_check_dir(cmd)
            elif op == "clipboardSet":
                handle_clipboard_set(cmd)
            elif op == "clipboardGet":
                handle_clipboard_get(cmd)
            elif op == "setTag":
                handle_set_tag(cmd)
            elif op == "setFolderColor":
                handle_set_folder_color(cmd)
            elif op == "previewText":
                handle_preview_text(cmd)
            elif op == "addSidebarItem":
                handle_add_sidebar_item(cmd)
            elif op == "removeSidebarItem":
                handle_remove_sidebar_item(cmd)
            elif op == "moveSidebarItem":
                handle_move_sidebar_item(cmd)
            elif op == "reorderSidebarItem":
                handle_reorder_sidebar_item(cmd)
            elif op == "addSidebarCategory":
                handle_add_sidebar_category(cmd)
            elif op == "removeSidebarCategory":
                handle_remove_sidebar_category(cmd)
            elif op == "moveSidebarCategory":
                handle_move_sidebar_category(cmd)
            elif op == "resetSidebar":
                handle_reset_sidebar(cmd)
            elif op == "getConfig":
                handle_get_config(cmd)
            elif op == "saveConfig":
                handle_save_config(cmd)
            elif op == "getDefaultFileManager":
                handle_get_default_file_manager(cmd)
            elif op == "setDefaultFileManager":
                handle_set_default_file_manager(cmd)
            elif op == "pickerResult":
                handle_picker_result(cmd)
            elif op == "undo":
                handle_undo(cmd)
            elif op == "redo":
                handle_redo(cmd)
        except Exception as e:
            emit({"event": "error", "message": str(e)})
    for t in bg_threads:
        if t.is_alive():
            t.join()


if __name__ == "__main__":
    main()
