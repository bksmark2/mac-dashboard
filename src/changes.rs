use std::{collections::{HashSet,VecDeque}, path::{Path,PathBuf}, sync::Mutex};

#[derive(Default)]
pub struct Journal(Mutex<Events>);
#[derive(Default)]
struct Events { revision: u64, changes: VecDeque<(u64,PathBuf)>, active: bool }
const LIMIT: usize = 8192;
pub enum Dirty { All, Branches(HashSet<PathBuf>) }

impl Journal {
    pub fn record(&self,path:PathBuf) {
        let mut state=self.0.lock().unwrap();
        state.revision+=1;
        let rev=state.revision;
        state.changes.push_back((rev,path));
        if state.changes.len()>LIMIT { state.changes.pop_front(); }
    }
    pub fn revision(&self)->u64 { self.0.lock().unwrap().revision }
    pub fn active(&self)->bool { self.0.lock().unwrap().active }
    pub fn dirty(&self,target:&Path,since:u64)->Dirty {
        let state=self.0.lock().unwrap();
        if state.changes.front().is_some_and(|(first,_)| *first>since.saturating_add(1)) {
            return Dirty::All;
        }
        let mut branches=HashSet::new();
        for (_,changed) in state.changes.iter().rev().take_while(|(rev,_)|*rev>since) {
            if target.starts_with(changed) { return Dirty::All; }
            if let Ok(rel)=changed.strip_prefix(target) {
                if let Some(first)=rel.components().next() { branches.insert(target.join(first)); }
            }
        }
        Dirty::Branches(branches)
    }
}

#[cfg(target_os="macos")]
pub mod mac {
    use super::*;
    use std::{ffi::{c_char,c_void,CStr,CString}, os::unix::{ffi::OsStrExt,fs::MetadataExt}, ptr, sync::Arc};
    type P=*mut c_void;
    type CF=*const c_void;
    type Callback=unsafe extern "C" fn(P,P,usize,P,*const u32,*const u64);
    #[link(name="CoreFoundation",kind="framework")]
    extern "C" {
        fn CFStringCreateWithCString(alloc:CF,s:*const c_char,encoding:u32)->CF;
        static kCFTypeArrayCallBacks: u8;
        fn CFArrayCreate(alloc:CF,values:*const CF,count:isize,callbacks:CF)->CF;
        fn CFRelease(obj:CF);
    }
    #[link(name="CoreServices",kind="framework")]
    extern "C" {
        fn FSEventStreamCreateRelativeToDevice(alloc:P,callback:Callback,ctx:*mut Context,device:i32,paths:CF,since:u64,latency:f64,flags:u32)->P;
        fn FSEventStreamSetDispatchQueue(stream:P,queue:P);
        fn FSEventStreamStart(stream:P)->u8;
        fn FSEventStreamInvalidate(stream:P);
        fn FSEventStreamRelease(stream:P);
        fn dispatch_get_global_queue(identifier:isize,flags:usize)->P;
    }
    #[repr(C)]
    struct Context { version:isize, info:P, retain:P, release:P, description:P }
    struct Watch { journal:Arc<Journal>, root:PathBuf, relative:PathBuf, cache:Option<PathBuf> }

    // The successful stream and context live for the lifetime of the engine process.
    pub fn start(root:&Path,journal:Arc<Journal>)->bool {
        let Ok(meta)=root.metadata() else{return false};
        let Ok(raw)=CString::new(root.as_os_str().as_bytes()) else{return false};
        let relative=unsafe {
            let mut stats=std::mem::MaybeUninit::<libc::statfs>::uninit();
            if libc::statfs(raw.as_ptr(),stats.as_mut_ptr())!=0 {return false}
            let stats=stats.assume_init();
            let mount=Path::new(std::ffi::OsStr::from_bytes(CStr::from_ptr(stats.f_mntonname.as_ptr()).to_bytes()));
            root.strip_prefix(mount).or_else(|_|root.strip_prefix("/")).unwrap_or(root).to_owned()
        };
        let cache=std::env::var_os("HOME").map(|home|{
            let home=PathBuf::from(home);
            if home.starts_with(root){home}else{root.join(home.strip_prefix("/").unwrap_or(&home))}
                .join("Library/Caches/MacBook Dashboard")
        });
        let info=Box::into_raw(Box::new(Watch{journal:journal.clone(),root:root.to_owned(),relative:relative.clone(),cache}));
        let mut ctx=Context{version:0,info:info.cast(),retain:ptr::null_mut(),release:ptr::null_mut(),description:ptr::null_mut()};
        unsafe {
            let path=CString::new(Path::new("/").join(&relative).as_os_str().as_bytes()).unwrap();
            let cf_path=CFStringCreateWithCString(ptr::null(),path.as_ptr(),0x0800_0100);
            if cf_path.is_null(){drop(Box::from_raw(info));return false}
            let paths=CFArrayCreate(ptr::null(),&cf_path,1,ptr::addr_of!(kCFTypeArrayCallBacks).cast());
            if paths.is_null(){CFRelease(cf_path);drop(Box::from_raw(info));return false}
            // WatchRoot plus FileEvents, so ordinary changes include the specific item path.
            let stream=FSEventStreamCreateRelativeToDevice(ptr::null_mut(),callback,&mut ctx,meta.dev() as i32,paths,u64::MAX,1.0,0x04|0x10);
            CFRelease(paths);
            CFRelease(cf_path);
            if !stream.is_null(){
                FSEventStreamSetDispatchQueue(stream,dispatch_get_global_queue(-32768,0));
                if FSEventStreamStart(stream)!=0 {
                    journal.0.lock().unwrap().active=true;
                    return true
                }
                FSEventStreamInvalidate(stream);
                FSEventStreamRelease(stream);
            }
            drop(Box::from_raw(info));
            false
        }
    }

    unsafe extern "C" fn callback(_:P,info:P,count:usize,paths:P,flags:*const u32,_:*const u64) {
        let watch=&*info.cast::<Watch>();
        let paths=paths.cast::<*const c_char>();
        for i in 0..count {
            let flag=*flags.add(i);
            if flag&0x10!=0 {continue} // HistoryDone
            if flag&0x2f!=0 { watch.journal.record(watch.root.clone()); continue; } // Dropped / unknown / root changed
            let raw=*paths.add(i);
            if raw.is_null(){continue}
            let rel=Path::new(std::ffi::OsStr::from_bytes(CStr::from_ptr(raw).to_bytes()));
            let target=if rel.starts_with(&watch.root){rel.to_owned()}else{
                let rel=rel.strip_prefix("/").unwrap_or(rel);
                let Ok(subpath)=rel.strip_prefix(&watch.relative) else{continue};
                watch.root.join(subpath)
            };
            if watch.cache.as_ref().is_some_and(|cache|target.starts_with(cache)) {continue}
            if target.components().any(|c|c.as_os_str().to_str().is_some_and(|name|crate::CLOUD.contains(&name))) {continue}
            watch.journal.record(target);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test] fn routes_changes_to_the_affected_branch_only() {
        let j=Journal::default();
        j.record("/data/Users/a/folder/file".into());
        j.record("/data/System/something".into());
        assert!(matches!(j.dirty(Path::new("/data/Users/a"),0),Dirty::Branches(b) if b==HashSet::from([PathBuf::from("/data/Users/a/folder")])));
        assert!(matches!(j.dirty(Path::new("/data/Library"),0),Dirty::Branches(b) if b.is_empty()));
        j.record("/data".into());
        assert!(matches!(j.dirty(Path::new("/data/Users/a"),0),Dirty::All));
    }
}
