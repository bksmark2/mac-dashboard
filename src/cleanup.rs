use serde::{Deserialize,Serialize};
use std::{collections::HashSet, fs, os::unix::fs::MetadataExt, path::{Path,PathBuf}, time::{Duration,SystemTime}};

#[derive(Clone, Copy, PartialEq, Eq)]
enum Scope { Files, Caches, Logs, Build, ReviewOnly }

struct Target { relative: &'static str, title: &'static str, reason: &'static str, icon: &'static str, days: u64, extensions: &'static [&'static str], scope: Scope }
const TARGETS: &[Target] = &[
    Target {relative:"Library/Caches/Homebrew/downloads",title:"Homebrew downloads",reason:"Installer downloads older than 14 days. Homebrew can download them again.",icon:"shippingbox.fill",days:14,extensions:&[],scope:Scope::Files},
    Target {relative:"Library/Logs/DiagnosticReports",title:"Crash reports",reason:"Diagnostic reports from the last 30 days are kept.",icon:"doc.text.magnifyingglass",days:30,extensions:&["ips","crash","diag","hang","spin"],scope:Scope::Files},
    Target {relative:"Library/Caches",title:"User caches",reason:"App caches can rebuild, but some may include offline content. Close the app and review each choice.",icon:"internaldrive",days:0,extensions:&[],scope:Scope::Caches},
    Target {relative:"Library/Logs",title:"Application logs",reason:"Diagnostic history used for troubleshooting. Close the owning app first.",icon:"doc.text",days:0,extensions:&[],scope:Scope::Logs},
    Target {relative:"Library/Developer/Xcode/DerivedData",title:"Xcode build files",reason:"Xcode can rebuild these. Finish any active builds and quit Xcode first.",icon:"hammer",days:0,extensions:&[],scope:Scope::Build},
    Target {relative:"Library/Developer/Xcode/DocumentationCache",title:"Xcode documentation cache",reason:"Downloaded documentation can be rebuilt.",icon:"book",days:0,extensions:&[],scope:Scope::Build},
    Target {relative:"Library/Developer/CoreSimulator/Caches",title:"Simulator caches",reason:"Generated cache data, not simulator devices. Close Simulator first.",icon:"iphone",days:0,extensions:&[],scope:Scope::Build},
    Target {relative:"Library/Developer/Xcode/iOS DeviceSupport",title:"iOS debug symbols",reason:"Review in Finder. Restoring symbols may require reconnecting the device.",icon:"iphone",days:0,extensions:&[],scope:Scope::ReviewOnly},
    Target {relative:"Library/Developer/Xcode/watchOS DeviceSupport",title:"watchOS debug symbols",reason:"Review in Finder. Restoring symbols may require reconnecting the device.",icon:"applewatch",days:0,extensions:&[],scope:Scope::ReviewOnly},
    Target {relative:"Library/Developer/Xcode/tvOS DeviceSupport",title:"tvOS debug symbols",reason:"Review in Finder. Restoring symbols may require reconnecting the device.",icon:"appletv",days:0,extensions:&[],scope:Scope::ReviewOnly},
    Target {relative:"Library/Application Support/MobileSync/Backup",title:"iPhone and iPad backups",reason:"Shown for review only. Manage backups in Finder.",icon:"externaldrive.badge.timemachine",days:0,extensions:&[],scope:Scope::ReviewOnly},
    Target {relative:".Trash",title:"Already in Trash",reason:"Shown for review only. Use Finder to restore or permanently remove items.",icon:"trash",days:0,extensions:&[],scope:Scope::ReviewOnly},
];
#[derive(Serialize)]
pub struct Item { id:String, name:String, bytes:u64 }
#[derive(Serialize)]
pub struct Suggestion { files:Vec<Item>, id: &'static str, title: &'static str, reason: &'static str, icon: &'static str, relative: &'static str, bytes:u64, count:u64, can_move:bool }
#[derive(Serialize)]
pub struct Review { suggestions: Vec<Suggestion>, bytes: u64, incomplete: bool }

fn folder(home:&Path, relative:&str) -> std::io::Result<Option<PathBuf>> {
    let mut path=home.to_owned();
    for component in Path::new(relative).components() {
        path.push(component);
        match fs::symlink_metadata(&path) {
            Ok(m) if m.is_dir() => {},
            Ok(_) => return Ok(None),
            Err(e) if e.kind()==std::io::ErrorKind::NotFound => return Ok(None),
            Err(e) => return Err(e),
        }
    }
    Ok(Some(path))
}

// Keep system, audio/licensing, cloud, known offline/download, and our own data out.
fn entry_allowed(target:&Target,name:&str) -> bool {
    if !valid_name(name) { return false; }
    let lower=name.to_ascii_lowercase();
    if target.scope==Scope::Caches || target.scope==Scope::Logs {
        let protected = ["com.apple", "cloudkit", "coreaudiod", "com.paceap", "com.native-instruments",
            "com.fabfilter", "com.spotify", "com.vorssaint", "com.local.macbookdashboard", "macbook dashboard",
            "ms-playwright", "huggingface", "ollama", "magnitude", "hermes"];
        if lower.ends_with(".localized") || protected.iter().any(|prefix|lower.starts_with(prefix)) { return false; }
    }
    if target.scope==Scope::Caches && lower=="homebrew" { return false; }
    if target.scope==Scope::Logs && lower=="diagnosticreports" { return false; }
    target.extensions.is_empty() || Path::new(name).extension().and_then(|e|e.to_str())
        .is_some_and(|e|target.extensions.contains(&e))
}

fn eligible(target:&Target,m:&fs::Metadata,now:SystemTime) -> bool {
    let owned=m.uid()==unsafe {libc::geteuid()};
    let kind=if m.is_dir() { target.scope!=Scope::Files } else { m.is_file() && m.nlink()==1 };
    owned && kind && (target.days==0 || m.modified().ok().and_then(|t|now.duration_since(t).ok())
        .is_some_and(|d|d>=Duration::from_secs(target.days*86400)))
}

fn measure(path:&Path,root:&fs::Metadata,remaining:&mut usize) -> Option<u64> {
    let uid=root.uid();
    let device=root.dev();
    let mut total=root.blocks().saturating_mul(512);
    if !root.is_dir() { return Some(total); }
    let mut pending=vec![(path.to_path_buf(),0)];
    while let Some((parent,depth))=pending.pop() {
        if depth>=48 { return None; }
        for item in fs::read_dir(parent).ok()? {
            if *remaining==0 { return None; }
            *remaining-=1;
            let item=item.ok()?;
            let m=item.path().symlink_metadata().ok()?;
            if m.uid()!=uid || m.dev()!=device || m.file_type().is_symlink() { return None; }
            if m.is_dir() {
                pending.push((item.path(),depth+1));
            } else if !m.is_file() || m.nlink()!=1 { return None; }
            total=total.saturating_add(m.blocks().saturating_mul(512));
        }
    }
    Some(total)
}

fn scan(home:&Path, now:SystemTime) -> Review {
    let mut review=Review{suggestions:Vec::new(),bytes:0,incomplete:false};
    let mut remaining=180_000;
    for target in TARGETS {
        let path=match folder(home,target.relative) {
            Ok(Some(p))=>p, Ok(None)=>continue, Err(_)=> { review.incomplete=true; continue; }
        };
        let Ok(dir)=fs::read_dir(path) else { review.incomplete=true; continue; };
        let mut bytes=0u64; let mut count=0u64; let mut seen=HashSet::new(); let mut files=Vec::new();
        for (index,entry) in dir.enumerate() {
            if index >= 25_000 { review.incomplete=true; break; }
            let Ok(entry)=entry else { review.incomplete=true; continue; };
            let Ok(name)=entry.file_name().into_string() else {continue;};
            if !entry_allowed(target,&name) { continue; }
            let Ok(m)=entry.path().symlink_metadata() else { review.incomplete=true; continue; };
            if !eligible(target,&m,now) { continue; }
            if !seen.insert((m.dev(),m.ino())) {continue;}
            let Some(allocated)=measure(&entry.path(),&m,&mut remaining) else { review.incomplete=true; continue; };
            if allocated==0 { continue; }
            bytes=bytes.saturating_add(allocated); count+=1;
            files.push(Item { id:identity(&m),name,bytes:allocated });
        }
        if count>0 { files.sort_by(|a,b| b.bytes.cmp(&a.bytes).then_with(|| a.name.cmp(&b.name))); files.truncate(200); review.suggestions.push(Suggestion{files,id:target.relative,title:target.title,reason:target.reason,icon:target.icon,relative:target.relative,bytes,count,can_move:target.scope!=Scope::ReviewOnly}); review.bytes=review.bytes.saturating_add(bytes); }
    }
    review
}

pub fn suggestions() -> Review {
    match std::env::var_os("HOME") {
        Some(home)=>scan(Path::new(&home),SystemTime::now()),
        None=>Review{suggestions:Vec::new(),bytes:0,incomplete:true},
    }
}

fn valid_name(name:&str) -> bool {
    !name.is_empty() && name.len()<=255 && !name.starts_with('.') && !name.contains('/')
        && !name.chars().any(|c|c.is_control())
}
fn identity(m:&fs::Metadata) -> String { format!("{}:{}:{}:{}",m.dev(),m.ino(),m.ctime(),m.ctime_nsec()) }

#[derive(Deserialize)]
pub struct Pick { category:String, name:String, id:String }
#[derive(Deserialize)]
pub struct Removal { picks:Vec<Pick> }
#[derive(Serialize)]
pub struct Removed { moved:usize, skipped:usize }

pub fn trash(request:Removal) -> Removed {
    let count=request.picks.len();
    let mut result=Removed{moved:0,skipped:count};
    if count==0 || count>200 {return result;}
    let Some(home)=std::env::var_os("HOME") else{return result;};
    let home=Path::new(&home);
    let trashed=home.join(".Trash");
    if !trashed.exists() {
        use std::os::unix::fs::DirBuilderExt;
        if fs::DirBuilder::new().mode(0o700).create(&trashed).is_err(){return result;}
    }
    let Ok(meta)=trashed.symlink_metadata() else{return result;};
    if !meta.is_dir() || meta.uid()!=unsafe {libc::geteuid()} {return result;}
    let now=SystemTime::now();
    for pick in request.picks {
        if trash_one(home,&trashed,meta.dev(),now,&pick).unwrap_or(false) {
            result.moved+=1; result.skipped-=1;
        }
    }
    result
}

fn open_directory(base:&Path,relative:&Path) -> std::io::Result<std::os::fd::OwnedFd> {
    use std::{ffi::CString,os::fd::{AsRawFd,FromRawFd,OwnedFd},os::unix::ffi::OsStrExt};
    let flags=libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC;
    let base=CString::new(base.as_os_str().as_bytes())?;
    let raw=unsafe {libc::open(base.as_ptr(),flags)};
    if raw<0 { return Err(std::io::Error::last_os_error()); }
    let mut fd=unsafe {OwnedFd::from_raw_fd(raw)};
    for component in relative.components() {
        let std::path::Component::Normal(name)=component else {
            return Err(std::io::Error::new(std::io::ErrorKind::InvalidInput,"Invalid directory"));
        };
        let name=CString::new(name.as_bytes())?;
        let raw=unsafe {libc::openat(fd.as_raw_fd(),name.as_ptr(),flags)};
        if raw<0 { return Err(std::io::Error::last_os_error()); }
        fd=unsafe {OwnedFd::from_raw_fd(raw)};
    }
    Ok(fd)
}

fn trash_one(home:&Path, trashed:&Path, device:u64, now:SystemTime, pick:&Pick) -> std::io::Result<bool> {
    use std::{ffi::CString,mem::MaybeUninit,os::fd::AsRawFd};
    extern "C" { fn renameatx_np(src_dir:libc::c_int,src:*const libc::c_char,dst_dir:libc::c_int,dst:*const libc::c_char,flags:libc::c_uint)->libc::c_int; }
    let Some(target)=TARGETS.iter().find(|t|t.relative==pick.category) else{return Ok(false);};
    if target.scope==Scope::ReviewOnly || !entry_allowed(target,&pick.name) {return Ok(false);}
    let Some(parent)=folder(home,target.relative)? else{return Ok(false);};
    let path=parent.join(&pick.name);
    let m=path.symlink_metadata()?;
    if m.dev()!=device || !eligible(target,&m,now) || identity(&m)!=pick.id ||
       (m.is_dir() && measure(&path,&m,&mut 180_000).is_none()) {return Ok(false);}
    let source=open_directory(home,Path::new(target.relative))?;
    let destination=open_directory(trashed,Path::new(""))?;
    let mut dst_meta=MaybeUninit::<libc::stat>::uninit();
    if unsafe {libc::fstat(destination.as_raw_fd(),dst_meta.as_mut_ptr())}!=0 {
        return Err(std::io::Error::last_os_error());
    }
    let dst_meta=unsafe {dst_meta.assume_init()};
    if dst_meta.st_uid!=unsafe {libc::geteuid()} || dst_meta.st_dev as u64!=device { return Ok(false); }
    let under=format!("Dashboard Cleanup-{}",SystemTime::now().duration_since(SystemTime::UNIX_EPOCH).unwrap_or_default().as_nanos());
    let src=CString::new(pick.name.as_str())?;
    for dest in [pick.name.as_str(),under.as_str()] {
        let dst=CString::new(dest)?;
        let mut current=MaybeUninit::<libc::stat>::uninit();
        if unsafe {libc::fstatat(source.as_raw_fd(),src.as_ptr(),current.as_mut_ptr(),libc::AT_SYMLINK_NOFOLLOW)}!=0 {
            return Err(std::io::Error::last_os_error());
        }
        let current=unsafe {current.assume_init()};
        if current.st_uid!=m.uid() || current.st_dev as u64!=device || current.st_ino!=m.ino()
            || current.st_ctime!=m.ctime() || current.st_ctime_nsec!=m.ctime_nsec() { return Ok(false); }
        if unsafe {renameatx_np(source.as_raw_fd(),src.as_ptr(),destination.as_raw_fd(),dst.as_ptr(),4)}==0 {
            return Ok(true);
        }
        let error=std::io::Error::last_os_error();
        if error.kind()!=std::io::ErrorKind::AlreadyExists{return Err(error);}
    }
    Ok(false)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_list_known_old_regular_files() {
        if unsafe { libc::geteuid() } == 0 { return; }
        let base=std::env::temp_dir().join(format!("macdash-cleanup-test-{}",std::process::id()));
        fs::create_dir(&base).unwrap();
        let logs=base.join(TARGETS[1].relative);
        fs::create_dir_all(&logs).unwrap();
        let file=logs.join("old.ips"); fs::write(&file,b"fixture").unwrap();
        let unrelated=logs.join("notes.txt"); fs::write(&unrelated,b"keep").unwrap();
        std::os::unix::fs::symlink(&file, logs.join("link.ips")).unwrap();
        assert!(scan(&base,SystemTime::now()).suggestions.is_empty());
        let later=SystemTime::now()+Duration::from_secs(31*86400);
        let all=scan(&base,later);
        assert_eq!(all.suggestions.len(),1);
        assert_eq!(all.suggestions[0].count,1);
        assert!(file.exists() && unrelated.exists());
        let trash=base.join(".Trash"); fs::create_dir(&trash).unwrap();
        let correct=identity(&file.symlink_metadata().unwrap());
        let mut pick=Pick{category:TARGETS[1].relative.into(),name:"old.ips".into(),id:"stale".into()};
        let dev=trash.metadata().unwrap().dev();
        assert!(!trash_one(&base,&trash,dev,later,&pick).unwrap());
        pick.id=correct;
        assert!(trash_one(&base,&trash,dev,later,&pick).unwrap());
        assert!(!file.exists() && trash.join("old.ips").exists() && unrelated.exists());
        fs::remove_dir_all(&base).unwrap();
    }
    #[test]
    fn review_caches_and_keep_protected_paths() {
        if unsafe {libc::geteuid()} == 0 { return; }
        let base=std::env::temp_dir().join(format!("macdash-cleanup-caches-{}",std::process::id()));
        fs::create_dir(&base).unwrap();
        let cache=base.join("Library/Caches");
        let safe=cache.join("com.example.editor");
        let protected=cache.join("com.apple.FontRegistry");
        let unsafe_dir=cache.join("com.example.link");
        let trash=base.join(".Trash");
        for dir in [&safe,&protected,&unsafe_dir,&trash] { fs::create_dir_all(dir).unwrap(); }
        fs::write(safe.join("render.cache"),vec![1u8;8192]).unwrap();
        fs::write(protected.join("fonts"),vec![1u8;8192]).unwrap();
        fs::write(trash.join("keep.bin"),vec![1u8;8192]).unwrap();
        std::os::unix::fs::symlink(&protected,unsafe_dir.join("link")).unwrap();
        let review=scan(&base,SystemTime::now());
        let group=review.suggestions.iter().find(|g|g.id=="Library/Caches").unwrap();
        assert_eq!(group.count,1);
        assert!(group.can_move);
        assert_eq!(group.files[0].name,"com.example.editor");
        assert!(group.files[0].bytes >= 8192);
        let bin=review.suggestions.iter().find(|g|g.id==".Trash").unwrap();
        assert!(!bin.can_move);
        let dev=trash.metadata().unwrap().dev();
        let blocked=Pick{category:".Trash".into(),name:"keep.bin".into(),id:bin.files[0].id.clone()};
        assert!(!trash_one(&base,&trash,dev,SystemTime::now(),&blocked).unwrap());
        let pick=Pick{category:group.id.into(),name:group.files[0].name.clone(),id:group.files[0].id.clone()};
        assert!(trash_one(&base,&trash,dev,SystemTime::now(),&pick).unwrap());
        assert!(!safe.exists() && protected.exists() && unsafe_dir.exists());
        assert!(trash.join("com.example.editor/render.cache").is_file() && trash.join("keep.bin").is_file());
        fs::remove_dir_all(&base).unwrap();
    }

}
