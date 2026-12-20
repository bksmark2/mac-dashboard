//! Scope and execution for a user-confirmed, recoverable move.
use std::{ffi::CString, fs, io, os::unix::{ffi::OsStrExt, fs::MetadataExt}, path::{Component, Path, PathBuf}, time::{SystemTime, UNIX_EPOCH}};

const HOME_FOLDERS: &[&str] = &["Desktop","Documents","Downloads","Movies","Music","Pictures","Public","Projects"];
const DENY: &[&str] = &["Library","Applications","CloudStorage","Mobile Documents","CloudDocs","System","Volumes","SC Info"];
const RENAME_EXCL: libc::c_uint = 4;
extern "C" { fn renamex_np(src: *const libc::c_char, dst: *const libc::c_char, flags: libc::c_uint) -> libc::c_int; }

fn bad() -> io::Error { io::Error::new(io::ErrorKind::PermissionDenied, "Location or item is outside the Trash scope") }

fn allowed_relative(path: &Path, user: &str) -> bool {
    let parts: Option<Vec<_>>=path.components().map(|c|match c { Component::Normal(n)=>n.to_str(), _=>None }).collect();
    let Some(parts)=parts else { return false; };
    if parts.iter().any(|n| n.starts_with('.') || n.chars().any(|c| c.is_control()) || DENY.contains(n)) { return false; }
    match parts.as_slice() {
        ["Users","Shared",first,..] => !first.is_empty(),
        ["Users",owner,folder,_,..] => *owner == user && HOME_FOLDERS.contains(folder),
        _=>false,
    }
}

fn identity(meta: &fs::Metadata) -> String {
    format!("{}:{}",meta.dev(),meta.ino())
}

pub fn eligible(root:&Path, path:&Path, meta:&fs::Metadata) -> Option<String> {
    let home=std::env::var_os("HOME")?;
    let user=Path::new(&home).file_name()?.to_str()?;
    let rel=path.strip_prefix(root).ok()?;
    let uid=unsafe { libc::geteuid() };
    if uid==0 || meta.uid()!=uid || !(meta.is_dir() || meta.is_file()) || !allowed_relative(rel,user) { return None; }
    // Never let this dashboard move its own checkout or any enclosing folder.
    let project=Path::new(env!("CARGO_MANIFEST_DIR")).canonicalize().ok();
    // macOS APFS exposes /Users via a firmlink. Compare both visible and Data-volume paths.
    let public=Path::new("/").join(rel);
    if project.as_ref().is_some_and(|p| p.starts_with(path) || path.starts_with(p) || p.starts_with(&public) || public.starts_with(p)) { return None; }
    Some(identity(meta))
}

fn stage_in_trash(root:&Path, rel:&str, expected:&str, permanent:bool) -> io::Result<PathBuf> {
    if rel.len()>2048 || expected.len()>64 { return Err(bad()); }
    let path=Path::new(rel);
    let name=path.file_name().ok_or_else(bad)?;
    let parent=path.parent().and_then(Path::to_str).ok_or_else(bad)?;
    let dir=super::resolve(root,parent).map_err(|_|bad())?;
    let item=dir.join(name);
    let meta=item.symlink_metadata()?;
    if eligible(root,&item,&meta).as_deref()!=Some(expected) { return Err(bad()); }

    if permanent { validate_tree(&item, meta.dev(), meta.uid())?; }
    let home=PathBuf::from(std::env::var_os("HOME").ok_or_else(bad)?);
    let trash=home.join(".Trash");
    if !trash.exists() {
        use std::os::unix::fs::DirBuilderExt;
        fs::DirBuilder::new().mode(0o700).create(&trash)?;
    }
    let tmeta=trash.symlink_metadata()?;
    if !tmeta.is_dir() || tmeta.uid()!=unsafe { libc::geteuid() } || tmeta.dev()!=meta.dev() { return Err(bad()); }
    let src=CString::new(item.as_os_str().as_bytes()).map_err(|_|bad())?;
    let tick=SystemTime::now().duration_since(UNIX_EPOCH).map_err(io::Error::other)?.as_nanos();
    for i in 0..5 {
        let target=if i==0 { trash.join(name) } else { trash.join(format!("{}-{tick}-{i}", name.to_string_lossy())) };
        let dst=CString::new(target.as_os_str().as_bytes()).map_err(|_|bad())?;
        let result=unsafe { renamex_np(src.as_ptr(),dst.as_ptr(),RENAME_EXCL) };
        if result==0 { return Ok(target); }
        let e=io::Error::last_os_error();
        if e.kind()!=io::ErrorKind::AlreadyExists { return Err(e); }
    }
    Err(io::Error::new(io::ErrorKind::AlreadyExists,"Could not choose a unique name in Trash"))
}


pub fn move_to_trash(root:&Path, rel:&str, expected:&str) -> io::Result<()> {
    stage_in_trash(root,rel,expected,false).map(|_|())
}

fn validate_tree(item:&Path, dev:u64, uid:u32) -> io::Result<()> {
    let mut pending = vec![item.to_owned()];
    while let Some(path) = pending.pop() {
        let m = path.symlink_metadata()?;
        if m.dev()!=dev || m.uid()!=uid { return Err(bad()); }
        if m.is_dir() {
            for entry in fs::read_dir(&path)? {
                pending.push(entry?.path());
            }
        }
    }
    Ok(())
}

pub fn delete_permanently(root:&Path, rel:&str, expected:&str) -> io::Result<()> {
    // Use the existing identity-checked, same-volume exclusive rename. Unlink only that item.
    let staged = stage_in_trash(root,rel,expected,true)?;
    let result = (|| {
        let m=staged.symlink_metadata()?;
        if identity(&m)!=expected || m.uid()!=unsafe { libc::geteuid() } { return Err(bad()); }
        if m.is_dir() { fs::remove_dir_all(&staged) } else { fs::remove_file(&staged) }
    })();
    result.map_err(|e| io::Error::other(format!("Permanent deletion did not finish. Check Trash for remaining contents: {e}")))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn scope_rules() {
        let check=|p| allowed_relative(Path::new(p),"m");
        for p in ["Users/m/Documents/example","Users/m/Downloads/folder/file","Users/Shared/Test"] { assert!(check(p)); }
        for p in ["/Users/m/Documents/item","Users/m/Documents","Users/m/Documents/../Library","Users/m/.Trash/item","Users/other/Documents/file","Users/Shared/Library/file","Users/Shared","System/item","Users/m/Documents/.git"] { assert!(!check(p),"{p}"); }
    }
}
