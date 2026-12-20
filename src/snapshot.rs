use serde_json::Value;
use std::{fs, io::{Read,Write}, os::unix::{fs::{DirBuilderExt,MetadataExt,OpenOptionsExt}, ffi::OsStrExt}, path::{Path,PathBuf}, time::{SystemTime,UNIX_EPOCH}};
const MAX:u64=12*1024*1024;

fn file(root:&Path,target:&Path)->Option<PathBuf>{
    if root!=Path::new("/System/Volumes/Data") {return None;}
    let rel=target.strip_prefix(root).ok()?;
    let dir=PathBuf::from(std::env::var_os("HOME")?).join("Library/Caches/MacBook Dashboard");
    if !dir.exists() { let _=fs::DirBuilder::new().mode(0o700).create(&dir); }
    let m=dir.symlink_metadata().ok()?;
    if !m.is_dir() || m.uid()!=unsafe{libc::geteuid()} || m.mode()&0o077!=0 {return None;}
    let id=rel.as_os_str().as_bytes().iter().fold(0xcbf29ce484222325u64,|h,&b|(h^u64::from(b)).wrapping_mul(0x100000001b3));
    Some(dir.join(format!("storage-v1-{id:016x}.json")))
}

pub fn load(root:&Path,target:&Path)->Option<Value>{
    let f=fs::OpenOptions::new().read(true).custom_flags(libc::O_NOFOLLOW).open(file(root,target)?).ok()?;
    let meta=f.metadata().ok()?;
    if !meta.is_file() || meta.len()>MAX || meta.uid()!=unsafe{libc::geteuid()} || meta.mode()&0o077!=0 {return None;}
    let data:Value=serde_json::from_reader(f.take(MAX)).ok()?;
    let rel=target.strip_prefix(root).ok()?.to_str()?;
    if data["path"].as_str()==Some(rel) && data["entries"].is_array(){Some(data)}else{None}
}

pub fn save(root:&Path,target:&Path,data:&Value){
    let Some(path)=file(root,target) else{return};
    let Ok(bytes)=serde_json::to_vec(data) else{return};
    if bytes.len() as u64>MAX{return;}
    let tick=SystemTime::now().duration_since(UNIX_EPOCH).map(|d|d.as_nanos()).unwrap_or_default();
    let tmp=path.with_extension(format!("{tick}.tmp"));
    if let Ok(mut f)=fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&tmp) {
        if f.write_all(&bytes).is_ok() {let _=fs::rename(&tmp,path);}
        let _=fs::remove_file(tmp);
    }
}

pub fn invalidate(root:&Path,target:&Path){
    if let Some(path)=file(root,target){let _=fs::remove_file(path);}
}
