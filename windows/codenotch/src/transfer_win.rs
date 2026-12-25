//! The Win32 an account transfer needs: files and folders only the current user can open, moves
//! that never replace, the system's file dialogs and a clipboard copy that is not kept.
//!
//! Uses nothing of the app, so it can be type-checked on its own where there is no Windows target.

use std::io;
use std::os::windows::ffi::{OsStrExt, OsStringExt};
use std::os::windows::io::FromRawHandle;
use std::path::{Path, PathBuf};
use windows::core::{PCWSTR, PWSTR};
use windows::Win32::Foundation::{CloseHandle, GlobalFree, LocalFree, ERROR_ALREADY_EXISTS, ERROR_CANCELLED, GENERIC_WRITE, HANDLE, HGLOBAL, HLOCAL, HWND};
use windows::Win32::Security::Authorization::{ConvertSidToStringSidW, ConvertStringSecurityDescriptorToSecurityDescriptorW};
use windows::Win32::Security::{GetTokenInformation, TokenUser, PSECURITY_DESCRIPTOR, SECURITY_ATTRIBUTES, TOKEN_QUERY, TOKEN_USER};
use windows::Win32::Storage::FileSystem::{
    CreateDirectoryW, CreateFileW, MoveFileExW, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, FILE_SHARE_MODE,
    MOVEFILE_REPLACE_EXISTING, MOVEFILE_WRITE_THROUGH,
};
use windows::Win32::System::Com::{CoCreateInstance, CoInitializeEx, CoTaskMemFree, CoUninitialize, CLSCTX_INPROC_SERVER, COINIT_APARTMENTTHREADED};
use windows::Win32::System::DataExchange::{CloseClipboard, EmptyClipboard, OpenClipboard, RegisterClipboardFormatW, SetClipboardData};
use windows::Win32::System::Memory::{GlobalAlloc, GlobalLock, GlobalUnlock, GMEM_MOVEABLE};
use windows::Win32::System::Threading::{GetCurrentProcess, OpenProcessToken};
use windows::Win32::UI::Shell::Common::COMDLG_FILTERSPEC;
use windows::Win32::UI::Shell::{FileOpenDialog, FileSaveDialog, IFileDialog, IFileOpenDialog, IFileSaveDialog, FOS_FORCEFILESYSTEM, SIGDN_FILESYSPATH};

fn wide(text: &std::ffi::OsStr) -> Vec<u16> {
    text.encode_wide().chain(Some(0)).collect()
}

/// Paths past MAX_PATH need the verbatim form, which only an absolute path of backslashes has.
fn wide_path(path: &Path) -> Vec<u16> {
    let text = path.as_os_str();
    let plain = text.to_string_lossy();
    if plain.len() >= 240 && path.is_absolute() && !plain.starts_with(r"\\") {
        let mut long = std::ffi::OsString::from(r"\\?\");
        long.push(plain.replace('/', r"\"));
        return wide(&long);
    }
    wide(text)
}

fn os_error(e: windows::core::Error) -> io::Error {
    // The Win32 code, so `AlreadyExists` and `NotFound` keep their kinds
    let code = e.code().0 as u32;
    if code & 0xFFFF_0000 == 0x8007_0000 { io::Error::from_raw_os_error((code & 0xFFFF) as i32) } else { io::Error::other(e) }
}

/// The current user's SID as text.
unsafe fn user_sid() -> io::Result<String> {
    let mut token = HANDLE::default();
    OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token).map_err(os_error)?;
    let mut buffer = [0u64; 64];
    let mut length = 0;
    let read = GetTokenInformation(token, TokenUser, Some(buffer.as_mut_ptr().cast()), std::mem::size_of_val(&buffer) as u32, &mut length);
    let _ = CloseHandle(token);
    read.map_err(os_error)?;
    let user = &*(buffer.as_ptr().cast::<TOKEN_USER>());
    let mut text = PWSTR::null();
    ConvertSidToStringSidW(user.User.Sid, &mut text).map_err(os_error)?;
    let sid = text.to_string().map_err(io::Error::other);
    let _ = LocalFree(HLOCAL(text.0.cast()));
    sid
}

/// Runs `use_them` with attributes giving the current user full control and nobody else, with
/// inheritance from the folder above switched off.
fn private<T>(use_them: impl FnOnce(*const SECURITY_ATTRIBUTES) -> io::Result<T>) -> io::Result<T> {
    unsafe {
        let sddl = wide(std::ffi::OsStr::new(&format!("D:P(A;OICI;FA;;;{})", user_sid()?)));
        let mut descriptor = PSECURITY_DESCRIPTOR::default();
        // 1 is SDDL_REVISION_1
        ConvertStringSecurityDescriptorToSecurityDescriptorW(PCWSTR(sddl.as_ptr()), 1, &mut descriptor, None).map_err(os_error)?;
        let attributes = SECURITY_ATTRIBUTES {
            nLength: std::mem::size_of::<SECURITY_ATTRIBUTES>() as u32,
            lpSecurityDescriptor: descriptor.0,
            bInheritHandle: false.into(),
        };
        let result = use_them(&attributes);
        let _ = LocalFree(HLOCAL(descriptor.0));
        result
    }
}

/// A new private file; fails when anything has the name.
pub fn create_file(path: &Path) -> io::Result<std::fs::File> {
    let name = wide_path(path);
    private(|attributes| unsafe {
        let handle = CreateFileW(PCWSTR(name.as_ptr()), GENERIC_WRITE.0, FILE_SHARE_MODE(0), Some(attributes), CREATE_NEW,
            FILE_ATTRIBUTE_NORMAL, HANDLE::default()).map_err(os_error)?;
        Ok(std::fs::File::from_raw_handle(handle.0 as _))
    })
}

/// A new private folder; false when the name is already taken.
pub fn create_dir(path: &Path) -> io::Result<bool> {
    let name = wide_path(path);
    private(|attributes| unsafe {
        match CreateDirectoryW(PCWSTR(name.as_ptr()), Some(attributes)) {
            Ok(()) => Ok(true),
            Err(e) if e.code() == ERROR_ALREADY_EXISTS.to_hresult() => Ok(false),
            Err(e) => Err(os_error(e)),
        }
    })
}

/// Moves `from` to `to`; without `replace`, an existing `to` makes it fail.
pub fn rename(from: &Path, to: &Path, replace: bool) -> io::Result<()> {
    let (from, to) = (wide_path(from), wide_path(to));
    let flags = if replace { MOVEFILE_WRITE_THROUGH | MOVEFILE_REPLACE_EXISTING } else { MOVEFILE_WRITE_THROUGH };
    unsafe { MoveFileExW(PCWSTR(from.as_ptr()), PCWSTR(to.as_ptr()), flags).map_err(os_error) }
}

/// The system's Save (`save`) or Open dialog for `.ringside` files, owned by `owner`. None when
/// the person cancels. Runs on a thread of its own, as COM wants.
pub fn choose_file(owner: isize, save: bool) -> Result<Option<PathBuf>, ()> {
    std::thread::spawn(move || unsafe {
        if CoInitializeEx(None, COINIT_APARTMENTTHREADED).is_err() {
            return Err(());
        }
        let chosen = dialog(HWND(owner as _), save);
        CoUninitialize();
        chosen.map_err(|_| ())
    })
    .join()
    .unwrap_or(Err(()))
}

unsafe fn dialog(owner: HWND, save: bool) -> windows::core::Result<Option<PathBuf>> {
    use windows::core::Interface;
    let dialog: IFileDialog = if save {
        CoCreateInstance::<_, IFileSaveDialog>(&FileSaveDialog, None, CLSCTX_INPROC_SERVER)?.cast()?
    } else {
        CoCreateInstance::<_, IFileOpenDialog>(&FileOpenDialog, None, CLSCTX_INPROC_SERVER)?.cast()?
    };
    let name = wide(std::ffi::OsStr::new("Ringside (*.ringside)"));
    let spec = wide(std::ffi::OsStr::new("*.ringside"));
    dialog.SetFileTypes(&[COMDLG_FILTERSPEC { pszName: PCWSTR(name.as_ptr()), pszSpec: PCWSTR(spec.as_ptr()) }])?;
    let options = dialog.GetOptions()?;
    dialog.SetOptions(options | FOS_FORCEFILESYSTEM)?;
    let extension = wide(std::ffi::OsStr::new("ringside"));
    dialog.SetDefaultExtension(PCWSTR(extension.as_ptr()))?;
    if save {
        let file = wide(std::ffi::OsStr::new("Ringside.ringside"));
        dialog.SetFileName(PCWSTR(file.as_ptr()))?;
    }
    // Cancel comes back as an error too, and it is the only one that means cancel
    match dialog.Show(owner) {
        Err(e) if e.code() == ERROR_CANCELLED.to_hresult() => return Ok(None),
        shown => shown?,
    }
    let text = dialog.GetResult()?.GetDisplayName(SIGDN_FILESYSPATH)?;
    let length = (0..).take_while(|&i| *text.0.add(i) != 0).count();
    let path = PathBuf::from(std::ffi::OsString::from_wide(std::slice::from_raw_parts(text.0, length)));
    CoTaskMemFree(Some(text.0 as *const _));
    Ok(Some(path))
}

unsafe fn global(bytes: &[u8]) -> windows::core::Result<HGLOBAL> {
    let memory = GlobalAlloc(GMEM_MOVEABLE, bytes.len())?;
    let to = GlobalLock(memory);
    if to.is_null() {
        let _ = GlobalFree(memory);
        return Err(windows::core::Error::from_win32());
    }
    std::ptr::copy_nonoverlapping(bytes.as_ptr(), to.cast(), bytes.len());
    // An error here only says the lock count reached zero
    let _ = GlobalUnlock(memory);
    Ok(memory)
}

/// Puts `text` on the clipboard marked so that clipboard history and cloud sync leave it out, by
/// the formats Windows documents for that. The marks go on first: with them refused, no text does.
pub fn copy_concealed(owner: isize, text: &str) -> Result<(), ()> {
    const CF_UNICODETEXT: u32 = 13;
    let data: Vec<u8> = text.encode_utf16().chain(Some(0)).flat_map(u16::to_le_bytes).collect();
    unsafe {
        // Another program may hold the clipboard for a moment
        let mut tries = 1;
        while OpenClipboard(HWND(owner as _)).is_err() {
            if tries == 8 {
                return Err(());
            }
            tries += 1;
            std::thread::sleep(std::time::Duration::from_millis(40));
        }
        let put = || -> windows::core::Result<()> {
            EmptyClipboard()?;
            let marks = ["ExcludeClipboardContentFromMonitorProcessing", "CanIncludeInClipboardHistory", "CanUploadToCloudClipboard"];
            for mark in marks {
                let name = wide(std::ffi::OsStr::new(mark));
                let format = RegisterClipboardFormatW(PCWSTR(name.as_ptr()));
                if format == 0 {
                    return Err(windows::core::Error::from_win32());
                }
                // A zero DWORD: "no" to the two questions, and ignored by the first
                let memory = global(&0u32.to_le_bytes())?;
                SetClipboardData(format, HANDLE(memory.0)).inspect_err(|_| { let _ = GlobalFree(memory); })?;
            }
            let memory = global(&data)?;
            SetClipboardData(CF_UNICODETEXT, HANDLE(memory.0)).inspect_err(|_| { let _ = GlobalFree(memory); })?;
            Ok(())
        };
        let result = put();
        let _ = CloseClipboard();
        result.map_err(|_| ())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use windows::Win32::Security::Authorization::{ConvertSecurityDescriptorToStringSecurityDescriptorW, GetNamedSecurityInfoW, SE_FILE_OBJECT};
    use windows::Win32::Security::DACL_SECURITY_INFORMATION;
    use windows::Win32::System::DataExchange::GetClipboardData;
    use windows::Win32::UI::WindowsAndMessaging::{CreateWindowExW, DestroyWindow, HMENU, HWND_MESSAGE, WINDOW_EX_STYLE, WINDOW_STYLE};

    /// A descriptor's access list as SDDL: `D:<flags>(<ace>)…`.
    unsafe fn sddl(descriptor: PSECURITY_DESCRIPTOR) -> String {
        let mut text = PWSTR::null();
        ConvertSecurityDescriptorToStringSecurityDescriptorW(descriptor, 1, DACL_SECURITY_INFORMATION, &mut text, None).unwrap();
        let all = text.to_string().unwrap();
        let _ = LocalFree(HLOCAL(text.0.cast()));
        all
    }

    fn access_list(path: &Path) -> String {
        let name = wide_path(path);
        unsafe {
            let mut descriptor = PSECURITY_DESCRIPTOR::default();
            GetNamedSecurityInfoW(PCWSTR(name.as_ptr()), SE_FILE_OBJECT, DACL_SECURITY_INFORMATION, None, None, None, None, &mut descriptor)
                .ok().unwrap();
            let all = sddl(descriptor);
            let _ = LocalFree(HLOCAL(descriptor.0));
            all
        }
    }

    /// The current user as this computer's SDDL writes them: an alias for some accounts.
    fn me() -> String {
        unsafe {
            let text = wide(std::ffi::OsStr::new(&format!("D:(A;;FA;;;{})", user_sid().unwrap())));
            let mut descriptor = PSECURITY_DESCRIPTOR::default();
            ConvertStringSecurityDescriptorToSecurityDescriptorW(PCWSTR(text.as_ptr()), 1, &mut descriptor, None).unwrap();
            let all = sddl(descriptor);
            let _ = LocalFree(HLOCAL(descriptor.0));
            all.trim_end_matches(')').rsplit(';').next().unwrap().to_string()
        }
    }

    #[test]
    fn a_sign_in_is_for_this_user_alone_and_the_export_takes_its_folders_list() {
        let folder = std::env::temp_dir().join(format!("codenotch-transfer-acl-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&folder);
        std::fs::create_dir(&folder).unwrap();
        let (export, private) = (folder.join("accounts.ringside"), folder.join("private"));
        assert!(create_dir(&private).unwrap());
        let sign_in = private.join(".credentials.json");
        crate::transfer_store::write_export(b"sealed", &export).unwrap();
        crate::transfer_store::write_file(b"secret", &sign_in, false, None).unwrap();

        for path in [&private, &sign_in] {
            let list = access_list(path);
            let (flags, aces) = list[2..].split_once('(').unwrap();
            assert!(flags.contains('P'), "{list}");
            assert!(!aces.contains('(') && aces.ends_with(&format!(";{})", me())), "{list}");
        }
        let list = access_list(&export);
        let (flags, aces) = list[2..].split_once('(').unwrap();
        assert!(!flags.contains('P'), "{list}");
        assert!(aces.split('(').all(|ace| ace.split(';').nth(1).is_some_and(|f| f.contains("ID"))), "{list}");
        std::fs::remove_dir_all(&folder).unwrap();
    }

    #[test]
    fn the_copied_code_is_marked_to_be_left_out_of_history_and_sync() {
        const CF_UNICODETEXT: u32 = 13;
        let class = wide(std::ffi::OsStr::new("STATIC"));
        unsafe {
            // A clipboard opened for no window takes no data
            let window = CreateWindowExW(WINDOW_EX_STYLE(0), PCWSTR(class.as_ptr()), PCWSTR::null(), WINDOW_STYLE(0), 0, 0, 0, 0,
                HWND_MESSAGE, HMENU::default(), None, None);
            let Ok(window) = window else { return println!("skipped: no window here") };
            if OpenClipboard(window).is_err() {
                let _ = DestroyWindow(window);
                return println!("skipped: no clipboard here");
            }
            let _ = CloseClipboard();
            copy_concealed(window.0 as isize, "ABCDE-FGHJK").unwrap();

            OpenClipboard(window).unwrap();
            let read = |format: u32, length: usize| {
                let memory = HGLOBAL(GetClipboardData(format).unwrap().0);
                let bytes = std::slice::from_raw_parts(GlobalLock(memory).cast::<u8>(), length).to_vec();
                let _ = GlobalUnlock(memory);
                bytes
            };
            let text: Vec<u8> = "ABCDE-FGHJK\0".encode_utf16().flat_map(u16::to_le_bytes).collect();
            assert_eq!(read(CF_UNICODETEXT, text.len()), text);
            for mark in ["ExcludeClipboardContentFromMonitorProcessing", "CanIncludeInClipboardHistory", "CanUploadToCloudClipboard"] {
                let name = wide(std::ffi::OsStr::new(mark));
                assert_eq!(read(RegisterClipboardFormatW(PCWSTR(name.as_ptr())), 4), [0; 4], "{mark}");
            }
            let _ = EmptyClipboard();
            let _ = CloseClipboard();
            let _ = DestroyWindow(window);
        }
    }
}
