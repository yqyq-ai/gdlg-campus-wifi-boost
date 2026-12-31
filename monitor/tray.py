"""Windows 托盘图标：纯 ctypes，不依赖第三方库，全程零可见窗口。"""
import ctypes
import threading
from ctypes import wintypes

user32 = ctypes.WinDLL("user32", use_last_error=True)
shell32 = ctypes.WinDLL("shell32", use_last_error=True)
kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)

WM_CLOSE = 0x0010
WM_DESTROY = 0x0002
WM_LBUTTONUP = 0x0202
WM_RBUTTONUP = 0x0205
WM_USER = 0x0400
WM_TRAY = WM_USER + 1
WM_APPLY = WM_USER + 2
WM_NOTIFY = WM_USER + 3

NIM_ADD, NIM_MODIFY, NIM_DELETE = 0, 1, 2
NIF_MESSAGE, NIF_ICON, NIF_TIP, NIF_INFO = 1, 2, 4, 0x10
NIIF_INFO, NIIF_WARNING = 1, 2

IMAGE_ICON = 1
LR_LOADFROMFILE = 0x0010
CW_USEDEFAULT = 0x80000000

TPM_RETURNCMD = 0x0100
TPM_NONOTIFY = 0x0080
TPM_RIGHTBUTTON = 0x0002
MF_STRING = 0x0000
MF_CHECKED = 0x0008
MF_SEPARATOR = 0x0800

ID_OPEN, ID_REFRESH, ID_QUIT = 1001, 1002, 1003
ID_ESCORT_AUTO, ID_ESCORT_ON, ID_ESCORT_OFF = 2001, 2002, 2003
ID_BOND_TOGGLE = 2010

WNDPROC = ctypes.WINFUNCTYPE(ctypes.c_ssize_t, wintypes.HWND, wintypes.UINT,
                             wintypes.WPARAM, wintypes.LPARAM)


class NOTIFYICONDATA(ctypes.Structure):
    _fields_ = [
        ("cbSize", wintypes.DWORD),
        ("hWnd", wintypes.HWND),
        ("uID", wintypes.UINT),
        ("uFlags", wintypes.UINT),
        ("uCallbackMessage", wintypes.UINT),
        ("hIcon", wintypes.HICON),
        ("szTip", wintypes.WCHAR * 128),
        ("dwState", wintypes.DWORD),
        ("dwStateMask", wintypes.DWORD),
        ("szInfo", wintypes.WCHAR * 256),
        ("uVersion", wintypes.UINT),
        ("szInfoTitle", wintypes.WCHAR * 64),
        ("dwInfoFlags", wintypes.DWORD),
        ("guidItem", ctypes.c_byte * 16),
        ("hBalloonIcon", wintypes.HICON),
    ]


class WNDCLASS(ctypes.Structure):
    _fields_ = [
        ("style", wintypes.UINT),
        ("lpfnWndProc", WNDPROC),
        ("cbClsExtra", ctypes.c_int),
        ("cbWndExtra", ctypes.c_int),
        ("hInstance", wintypes.HINSTANCE),
        ("hIcon", wintypes.HICON),
        ("hCursor", wintypes.HANDLE),
        ("hbrBackground", wintypes.HBRUSH),
        ("lpszMenuName", wintypes.LPCWSTR),
        ("lpszClassName", wintypes.LPCWSTR),
    ]


user32.DefWindowProcW.argtypes = [wintypes.HWND, wintypes.UINT, wintypes.WPARAM, wintypes.LPARAM]
user32.DefWindowProcW.restype = ctypes.c_ssize_t
user32.PostMessageW.argtypes = [wintypes.HWND, wintypes.UINT, wintypes.WPARAM, wintypes.LPARAM]
user32.PostQuitMessage.argtypes = [ctypes.c_int]
user32.RegisterClassW.argtypes = [ctypes.POINTER(WNDCLASS)]
user32.RegisterClassW.restype = ctypes.c_ushort
user32.CreateWindowExW.argtypes = [
    wintypes.DWORD, wintypes.LPCWSTR, wintypes.LPCWSTR, wintypes.DWORD,
    ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_int,
    wintypes.HWND, wintypes.HMENU, wintypes.HINSTANCE, wintypes.LPVOID,
]
user32.CreateWindowExW.restype = wintypes.HWND
user32.GetMessageW.argtypes = [ctypes.POINTER(wintypes.MSG), wintypes.HWND,
                               wintypes.UINT, wintypes.UINT]
user32.GetMessageW.restype = ctypes.c_int
user32.TranslateMessage.argtypes = [ctypes.POINTER(wintypes.MSG)]
user32.DispatchMessageW.argtypes = [ctypes.POINTER(wintypes.MSG)]
user32.DispatchMessageW.restype = ctypes.c_ssize_t
user32.RegisterWindowMessageW.argtypes = [wintypes.LPCWSTR]
user32.RegisterWindowMessageW.restype = wintypes.UINT
user32.LoadImageW.argtypes = [wintypes.HINSTANCE, wintypes.LPCWSTR, wintypes.UINT,
                              ctypes.c_int, ctypes.c_int, wintypes.UINT]
user32.LoadImageW.restype = wintypes.HANDLE
user32.CreatePopupMenu.restype = wintypes.HMENU
user32.AppendMenuW.argtypes = [wintypes.HMENU, wintypes.UINT, ctypes.c_size_t, wintypes.LPCWSTR]
user32.TrackPopupMenu.argtypes = [wintypes.HMENU, wintypes.UINT, ctypes.c_int, ctypes.c_int,
                                  ctypes.c_int, wintypes.HWND, ctypes.c_void_p]
user32.TrackPopupMenu.restype = ctypes.c_int
user32.DestroyMenu.argtypes = [wintypes.HMENU]
user32.GetCursorPos.argtypes = [ctypes.POINTER(wintypes.POINT)]
user32.SetForegroundWindow.argtypes = [wintypes.HWND]
shell32.Shell_NotifyIconW.argtypes = [wintypes.DWORD, ctypes.POINTER(NOTIFYICONDATA)]
shell32.Shell_NotifyIconW.restype = wintypes.BOOL
kernel32.GetModuleHandleW.argtypes = [wintypes.LPCWSTR]
kernel32.GetModuleHandleW.restype = wintypes.HMODULE


class Tray:
    def __init__(self, icon_paths, title, on_open, on_refresh, on_quit,
                 get_menu_state=None, on_escort_mode=None, on_bond_toggle=None):
        self.icon_paths = icon_paths
        self.title = title
        self.on_open = on_open
        self.on_refresh = on_refresh
        self.on_quit = on_quit
        self.get_menu_state = get_menu_state or (lambda: {})
        self.on_escort_mode = on_escort_mode or (lambda m: None)
        self.on_bond_toggle = on_bond_toggle or (lambda: None)
        self.hwnd = None
        self.icons = {}
        self._nid = None
        self._pending = None
        self._pending_notify = None
        self._lock = threading.Lock()
        self._taskbar_msg = 0
        self._wndproc = WNDPROC(self._proc)

    def _proc(self, hwnd, msg, wparam, lparam):
        if msg == WM_TRAY:
            low = lparam & 0xFFFF
            if low == WM_LBUTTONUP:
                self.on_open()
            elif low == WM_RBUTTONUP:
                self._menu(hwnd)
            return 0
        if msg == WM_APPLY:
            self._apply()
            return 0
        if msg == WM_NOTIFY:
            self._apply_notify()
            return 0
        if msg == WM_CLOSE:
            user32.DestroyWindow(hwnd)
            return 0
        if msg == WM_DESTROY:
            self._remove_icon()
            user32.PostQuitMessage(0)
            return 0
        if self._taskbar_msg and msg == self._taskbar_msg:
            self._add_icon()
            return 0
        return user32.DefWindowProcW(hwnd, msg, wparam, lparam)

    def _menu(self, hwnd):
        st = self.get_menu_state() or {}
        esc_avail = bool(st.get("escort_available"))
        edev = st.get("escort_dev") or "eth1"
        emode = st.get("escort_mode", "auto")
        eact = bool(st.get("escort_active"))
        bond_avail = bool(st.get("bond_available"))
        brun = bool(st.get("bond_running"))
        bok = st.get("bond_up_ok", 0)
        btot = st.get("bond_total", 0)

        menu = user32.CreatePopupMenu()
        user32.AppendMenuW(menu, MF_STRING, ID_OPEN, "打开监控窗口")
        user32.AppendMenuW(menu, MF_STRING, ID_REFRESH, "立即刷新")
        if esc_avail:
            user32.AppendMenuW(menu, MF_SEPARATOR, 0, None)
            user32.AppendMenuW(
                menu, MF_STRING | (MF_CHECKED if emode == "auto" else 0),
                ID_ESCORT_AUTO, "游戏护航：自动模式（默认）" + (" [护航中]" if (emode == "auto" and eact) else ""))
            user32.AppendMenuW(
                menu, MF_STRING | (MF_CHECKED if emode == "force_on" else 0),
                ID_ESCORT_ON, "游戏护航：强制开启（独占 %s）" % edev)
            user32.AppendMenuW(
                menu, MF_STRING | (MF_CHECKED if emode == "force_off" else 0),
                ID_ESCORT_OFF, "游戏护航：强制关闭")
        if bond_avail:
            user32.AppendMenuW(menu, MF_SEPARATOR, 0, None)
            bond_lbl = "国内单流聚合：已开启 (%d/%d) — 点击关闭" % (bok, btot) if brun else "国内单流聚合：已关闭 — 点击开启"
            user32.AppendMenuW(menu, MF_STRING | (MF_CHECKED if brun else 0), ID_BOND_TOGGLE, bond_lbl)
        user32.AppendMenuW(menu, MF_SEPARATOR, 0, None)
        user32.AppendMenuW(menu, MF_STRING, ID_QUIT, "退出")
        pt = wintypes.POINT()
        user32.GetCursorPos(ctypes.byref(pt))
        user32.SetForegroundWindow(hwnd)
        cmd = user32.TrackPopupMenu(
            menu, TPM_RETURNCMD | TPM_NONOTIFY | TPM_RIGHTBUTTON,
            pt.x, pt.y, 0, hwnd, None)
        user32.DestroyMenu(menu)
        if cmd == ID_OPEN:
            self.on_open()
        elif cmd == ID_REFRESH:
            self.on_refresh()
        elif cmd == ID_ESCORT_AUTO:
            self.on_escort_mode("auto")
        elif cmd == ID_ESCORT_ON:
            self.on_escort_mode("force_on")
        elif cmd == ID_ESCORT_OFF:
            self.on_escort_mode("force_off")
        elif cmd == ID_BOND_TOGGLE:
            self.on_bond_toggle()
        elif cmd == ID_QUIT:
            self.on_quit()

    def _load_icons(self):
        for key, path in self.icon_paths.items():
            self.icons[key] = user32.LoadImageW(None, path, IMAGE_ICON, 0, 0, LR_LOADFROMFILE)

    def _add_icon(self):
        nid = NOTIFYICONDATA()
        nid.cbSize = ctypes.sizeof(NOTIFYICONDATA)
        nid.hWnd = self.hwnd
        nid.uID = 1
        nid.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP
        nid.uCallbackMessage = WM_TRAY
        nid.hIcon = self.icons.get("ok")
        nid.szTip = self.title[:127]
        shell32.Shell_NotifyIconW(NIM_ADD, ctypes.byref(nid))
        self._nid = nid

    def _remove_icon(self):
        if self._nid is not None:
            shell32.Shell_NotifyIconW(NIM_DELETE, ctypes.byref(self._nid))
            self._nid = None

    def _apply(self):
        with self._lock:
            pending, self._pending = self._pending, None
        if not pending or self._nid is None:
            return
        level, tip = pending
        nid = self._nid
        nid.uFlags = NIF_ICON | NIF_TIP
        nid.hIcon = self.icons.get(level) or self.icons.get("ok")
        nid.szTip = tip[:127]
        shell32.Shell_NotifyIconW(NIM_MODIFY, ctypes.byref(nid))

    def set_state(self, level, tip):
        """可在任意线程调用。"""
        with self._lock:
            self._pending = (level, tip)
        if self.hwnd:
            user32.PostMessageW(self.hwnd, WM_APPLY, 0, 0)

    def _apply_notify(self):
        with self._lock:
            pending, self._pending_notify = self._pending_notify, None
        if not pending or self._nid is None:
            return
        title, text, warn = pending
        nid = self._nid
        nid.uFlags = NIF_INFO
        nid.szInfoTitle = str(title)[:63]
        nid.szInfo = str(text)[:255]
        nid.dwInfoFlags = NIIF_WARNING if warn else NIIF_INFO
        shell32.Shell_NotifyIconW(NIM_MODIFY, ctypes.byref(nid))

    def notify(self, title, text, warn=False):
        """可在任意线程调用，弹出 Windows 托盘气泡通知。"""
        with self._lock:
            self._pending_notify = (title, text, bool(warn))
        if self.hwnd:
            user32.PostMessageW(self.hwnd, WM_NOTIFY, 0, 0)

    def quit(self):
        if self.hwnd:
            user32.PostMessageW(self.hwnd, WM_CLOSE, 0, 0)

    def run(self):
        hinst = kernel32.GetModuleHandleW(None)
        cls = WNDCLASS()
        cls.lpfnWndProc = self._wndproc
        cls.hInstance = hinst
        cls.lpszClassName = "LineMonitorTray"
        if not user32.RegisterClassW(ctypes.byref(cls)):
            raise ctypes.WinError(ctypes.get_last_error())
        self.hwnd = user32.CreateWindowExW(
            0, "LineMonitorTray", "LineMonitorTrayHidden", 0,
            CW_USEDEFAULT, CW_USEDEFAULT, 0, 0,
            None, None, hinst, None)
        if not self.hwnd:
            raise ctypes.WinError(ctypes.get_last_error())
        self._taskbar_msg = user32.RegisterWindowMessageW("TaskbarCreated")
        self._load_icons()
        self._add_icon()

        msg = wintypes.MSG()
        while user32.GetMessageW(ctypes.byref(msg), None, 0, 0) > 0:
            user32.TranslateMessage(ctypes.byref(msg))
            user32.DispatchMessageW(ctypes.byref(msg))
