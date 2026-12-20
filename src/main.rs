mod changes;
mod cleanup;
mod metrics;
mod trash;
mod snapshot;
use axum::{extract::{Query, State}, http::{HeaderMap, StatusCode}, response::{IntoResponse, Response}, routing::{get, post}, Json, Router};
use serde::Deserialize;
use serde_json::{json, Value};
use std::{collections::HashMap, fs, io, os::unix::{ffi::OsStrExt, fs::MetadataExt}, path::{Component, Path, PathBuf}, sync::{Arc, Mutex}, time::{Duration, Instant}};
use tokio::{process::Command, sync::Semaphore};

const PORT: u16 = 18438;
const CLOUD: &[&str] = &["Mobile Documents", "CloudStorage", "CloudDocs"];
type ResultJson = (StatusCode, Json<Value>);
fn ok(v: Value) -> ResultJson { (StatusCode::OK, Json(v)) }
fn error(status: StatusCode, msg: &str) -> ResultJson { (status, Json(json!({"error":msg}))) }
fn scanning(root:&Path,target:&Path, preview:bool) -> ResultJson {
    let mut payload=json!({"scanning":true});
    if preview {
        if let Ok(rel)=target.strip_prefix(root) {
            let mut crumbs=vec![json!({"name":"Macintosh HD · Data","path":""})];
            let mut p=PathBuf::new();
            for c in rel.components() { p.push(c); crumbs.push(json!({"name":c.as_os_str().to_string_lossy(),"path":p.to_string_lossy()})); }
            let mut folders=fs::read_dir(target).into_iter().flatten().filter_map(Result::ok)
                .filter_map(|c| {
                    let name=c.file_name().into_string().ok()?;
                    if name.starts_with('.') || CLOUD.contains(&name.as_str()) || name.chars().any(|c|c.is_control()) || !c.file_type().ok()?.is_dir(){return None;}
                    let path=rel.join(&name);
                    Some((name,path))
                }).take(500).collect::<Vec<_>>();
            folders.sort_by_key(|(name,_)|name.to_lowercase());
            let entries=folders.into_iter().map(|(name,path)|json!({"name":name,"path":path,"bytes":null,"kind":"folder","can_trash":false})).collect::<Vec<_>>();
            payload=json!({"scanning":true,"entries":entries,"crumbs":crumbs,"total":null,"path":rel});
        }
    }
    (StatusCode::ACCEPTED, Json(payload))
}

#[derive(Clone)]
struct App {
    root: PathBuf,
    host: String,
    native: bool,
    jobs: Arc<Mutex<HashMap<PathBuf, Scan>>>,
    worker: Arc<Semaphore>,
    changes: Arc<changes::Journal>,
}
type ScanResult = Result<Value, (StatusCode, &'static str)>;
enum Scan { Pending(Option<Value>), Done(Instant, u64, ScanResult) }
#[derive(Deserialize, Default)]
struct StorageQuery { #[serde(default)] path: String, refresh: Option<u8>, preview: Option<u8> }

fn resolve(root: &Path, rel: &str) -> io::Result<PathBuf> {
    let bad = || io::Error::new(io::ErrorKind::InvalidInput, "Outside scan scope");
    if rel.len() > 2048 || rel.chars().any(|c| c.is_control()) { return Err(bad()); }
    let mut target = root.to_path_buf();
    for part in Path::new(rel).components() {
        match part {
            Component::Normal(name) => {
                if name.to_str().is_some_and(|n| CLOUD.contains(&n)) { return Err(bad()); }
                target.push(name);
                if target.symlink_metadata()?.file_type().is_symlink() { return Err(bad()); }
            }
            Component::CurDir => {},
            _ => return Err(bad()),
        }
    }
    let target = target.canonicalize()?;
    let meta = target.metadata()?;
    if !target.starts_with(root) || !meta.is_dir() || meta.dev() != root.metadata()?.dev() { return Err(bad()); }
    Ok(target)
}

async fn scan(root: &Path, target: &Path) -> ScanResult {
    measure(root,target,None).await
}

async fn measure(root: &Path, target: &Path, reuse: Option<(Value,std::collections::HashSet<PathBuf>)>) -> ScanResult {
    let failed = (StatusCode::SERVICE_UNAVAILABLE, "This folder could not be measured.");
    let mut command = Command::new("/usr/bin/du");
    command.args(["-k", "-x", "-d", if reuse.is_some() {"0"}else{"1"}, "-I", "Mobile Documents", "-I", "CloudStorage", "-I", "CloudDocs"]);
    let mut bytes=HashMap::new();
    let mut incomplete=false;
    let mut targets=0;
    if let Some((old,dirty))=&reuse {
        incomplete=old["incomplete"].as_bool().unwrap_or(false);
        for entry in old["entries"].as_array().into_iter().flatten() {
            if entry["kind"]!="folder" {continue}
            if let (Some(path),Some(size))=(entry["path"].as_str(),entry["bytes"].as_u64()) {
                let child=root.join(path);
                if child.parent()==Some(target) && !dirty.contains(&child) {
                    bytes.insert(child.as_os_str().as_bytes().to_vec(),size);
                }
            }
        }
        let device=target.metadata().map_err(|_|failed)?.dev();
        for child in dirty {
            if child.parent()==Some(target) && child.symlink_metadata().is_ok_and(|m|m.is_dir() && m.dev()==device) {
                command.arg(child);
                targets+=1;
            }
        }
    } else {
        command.arg(target);
        targets=1;
    }
    if targets>0 {
        let output = tokio::time::timeout(Duration::from_secs(240), command.env("LC_ALL","C").kill_on_drop(true).output())
            .await.map_err(|_|(StatusCode::SERVICE_UNAVAILABLE,"This folder took too long to measure. Trying again automatically."))?
            .map_err(|_|failed)?;
        incomplete|=!output.status.success();
        for line in output.stdout.split(|b| *b == b'\n') {
            if let Some(i)=line.iter().position(|b|*b==b'\t') {
                if let Ok(n)=std::str::from_utf8(&line[..i]).unwrap_or("").parse::<u64>() {
                    bytes.insert(line[i+1..].to_vec(),n.saturating_mul(1024));
                }
            }
        }
    }
    let (root,target)=(root.to_owned(),target.to_owned());
    tokio::task::spawn_blocking(move || {
        let rel=target.strip_prefix(&root).map_err(|_|failed)?;
        let relative=rel.to_str().ok_or(failed)?;
        let device = target.metadata().map_err(|_|failed)?.dev();
        let mut entries = Vec::<(u64, String, Value)>::new();
        let mut seen = std::collections::HashSet::new();
        for child in fs::read_dir(&target).map_err(|e| if e.kind() == io::ErrorKind::PermissionDenied {
            (StatusCode::FORBIDDEN, "macOS does not permit reading this folder.")
        } else { failed })? {
            let Ok(child) = child else { incomplete = true; continue };
            let Ok(name) = child.file_name().into_string() else { incomplete = true; continue };
            if CLOUD.contains(&name.as_str()) { continue; }
            if name.chars().any(|c| c.is_control()) { incomplete = true; continue; }
            let Ok(meta) = child.path().symlink_metadata() else { incomplete = true; continue };
            if meta.dev() != device { continue; }
            let (kind, size) = if meta.is_dir() {
                let Some(size) = bytes.get(child.path().as_os_str().as_bytes()) else { incomplete = true; continue };
                ("folder", *size)
            } else {
                if !seen.insert((meta.dev(), meta.ino())) { continue; }
                ("file", meta.blocks().saturating_mul(512))
            };
            let path = if relative.is_empty() { name.clone() } else { format!("{relative}/{name}") };
            let trash_id = trash::eligible(&root, &child.path(), &meta);
            entries.push((size, name.to_lowercase(), json!({"name":name,"path":path,"bytes":size,"kind":kind,"can_trash":trash_id.is_some(),"trash_id":trash_id})));
        }
        entries.sort_by(|a,b| b.0.cmp(&a.0).then_with(|| a.1.cmp(&b.1)));
        let total = entries.iter().fold(0u64, |sum,e| sum.saturating_add(e.0));
        let entries = entries.into_iter().map(|(_,_,v)| v).collect::<Vec<_>>();
        let mut crumbs = vec![json!({"name":"Macintosh HD · Data","path":""})];
        let mut p = PathBuf::new();
        for c in rel.components() {
            p.push(c);
            crumbs.push(json!({"name":c.as_os_str().to_string_lossy(),"path":p.to_string_lossy()}));
        }
        let scanned_at = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default().as_secs();
        Ok(json!({"path":relative,"crumbs":crumbs,"total":total,"entries":entries,"incomplete":incomplete,"scanned_at":scanned_at}))
    }).await.map_err(|_|failed)?
}

async fn storage(State(app): State<App>, Query(q): Query<StorageQuery>) -> ResultJson {
    let target = match resolve(&app.root, &q.path) {
        Ok(p) => p,
        Err(e) if e.kind() == io::ErrorKind::PermissionDenied =>
            return error(StatusCode::FORBIDDEN, "macOS does not permit reading this folder."),
        Err(_) => return error(StatusCode::NOT_FOUND, "Folder is missing or not available on this volume."),
    };
    let mut jobs = app.jobs.lock().unwrap_or_else(|e|e.into_inner());
    let revision=app.changes.revision();
    let refresh=q.refresh==Some(1);
    let mut saved=None;
    let mut reuse=None;
    let pending_response=|saved:Option<&Value>| {
        if let Some(old)=saved {
            let mut payload=old.clone();
            payload["scanning"]=json!(true);
            (StatusCode::ACCEPTED,Json(payload))
        }else{scanning(&app.root,&target,q.preview==Some(1))}
    };
    match jobs.get(&target) {
        Some(Scan::Pending(old)) => return pending_response(old.as_ref()),
        Some(Scan::Done(t,_,Err((code,s)))) if !refresh && t.elapsed()<Duration::from_secs(20) => return error(*code,s),
        Some(Scan::Done(t,rev,Ok(old))) => {
            saved=Some(old.clone());
            if !refresh {
                let dirty=app.changes.dirty(&target,*rev);
                let fallback=!app.changes.active() && t.elapsed()>=Duration::from_secs(60);
                let expired=t.elapsed()>=Duration::from_secs(1800);
                if !fallback && !expired {
                    match dirty {
                        changes::Dirty::Branches(branches) if branches.is_empty()=>return ok(old.clone()),
                        // Batch bursts of file changes instead of starting another disk walk every second.
                        _ if t.elapsed()<Duration::from_secs(12)=>return ok(old.clone()),
                        changes::Dirty::Branches(branches) if branches.len()<=16=>reuse=Some((old.clone(),branches)),
                        _=>{}
                    }
                }
            }
        }
        _=>{if !refresh {saved=snapshot::load(&app.root,&target);}}
    }
    if jobs.values().filter(|j|matches!(j,Scan::Pending(_))).count() >= 4 {
        return pending_response(saved.as_ref());
    }
    if jobs.len()>=32 {
        if let Some(k)=jobs.iter().filter_map(|(k,j)|match j { Scan::Done(t,_,_)=>Some((k,t)), _=>None })
            .min_by_key(|(_,t)|*t).map(|(k,_)|k.clone()) { jobs.remove(&k); }
    }
    let response=pending_response(saved.as_ref());
    jobs.insert(target.clone(),Scan::Pending(saved));
    let worker_app=app.clone();
    tokio::spawn(async move {
        let _slot=worker_app.worker.acquire().await.expect("storage queue");
        // Use the revision captured at dispatch below so changes during a queued or
        // running scan remain dirty instead of being silently acknowledged.
        let result=if reuse.is_none(){scan(&worker_app.root,&target).await}else{measure(&worker_app.root,&target,reuse).await};
        if let Ok(data)=&result { snapshot::save(&worker_app.root,&target,data); }
        worker_app.jobs.lock().unwrap_or_else(|e|e.into_inner()).insert(target,Scan::Done(Instant::now(),revision,result));
    });
    response
}

#[derive(Deserialize)]
struct TrashRequest { path: String, trash_id: String }
async fn move_to_trash(State(app): State<App>, headers: HeaderMap, Json(body): Json<TrashRequest>) -> ResultJson {
    handle_removal(app,headers,body,false).await
}

async fn delete_permanently(State(app): State<App>, headers: HeaderMap, Json(body): Json<TrashRequest>) -> ResultJson {
    handle_removal(app,headers,body,true).await
}

async fn handle_removal(app:App, headers:HeaderMap, body:TrashRequest, permanent:bool) -> ResultJson {
    if permanent && !app.native { return error(StatusCode::FORBIDDEN, "Permanent deletion is available only in the native dashboard."); }
    let expected_origin = format!("http://{}",app.host);
    if headers.get("origin").and_then(|v|v.to_str().ok()) != Some(expected_origin.as_str()) {
        return error(StatusCode::FORBIDDEN, "Only the local dashboard can request a move to Trash.");
    }
    let root=app.root.clone();
    let affected=app.root.join(&body.path);
    match tokio::task::spawn_blocking(move || if permanent { trash::delete_permanently(&root,&body.path,&body.trash_id) } else { trash::move_to_trash(&root,&body.path,&body.trash_id) }).await {
        Ok(Ok(())) => {
            app.changes.record(affected.clone());
            let mut jobs=app.jobs.lock().unwrap_or_else(|e|e.into_inner());
            if let Some(parent)=affected.parent() {
                jobs.retain(|p,v|matches!(v,Scan::Pending(_)) || (p!=parent && !p.starts_with(&affected)));
                snapshot::invalidate(&app.root,parent);
                snapshot::invalidate(&app.root,&affected);
            }
            ok(json!({"trashed":true}))
        },
        Ok(Err(e)) if e.kind()==io::ErrorKind::NotFound =>
            error(StatusCode::NOT_FOUND,"That item no longer exists. Storage will update automatically."),
        Ok(Err(e)) if matches!(e.kind(),io::ErrorKind::PermissionDenied) =>
            error(StatusCode::FORBIDDEN,"This item changed or macOS requires Finder permission. Nothing was moved."),
        Ok(Err(ref e)) if permanent && e.kind()==io::ErrorKind::Other => (StatusCode::SERVICE_UNAVAILABLE,Json(json!({"error":e.to_string()}))),
        _ if permanent => error(StatusCode::SERVICE_UNAVAILABLE,"The item could not be permanently deleted."),
        _ => error(StatusCode::SERVICE_UNAVAILABLE,"The item could not be moved to Trash. Nothing was permanently deleted."),
    }
}

fn allow(headers: &HeaderMap, host: &str) -> bool {
    let h = |key| headers.get(key).and_then(|v|v.to_str().ok());
    h("host") == Some(host) && h("sec-fetch-site") != Some("cross-site")
        && h("origin").is_none_or(|o| o == format!("http://{host}"))
}

#[tokio::main]
async fn main() {
    let native_token = std::env::var("MACDASH_NATIVE_TOKEN").ok().filter(|s| !s.is_empty());
    let mut args = std::env::args().skip(1);
    let mut port=PORT;
    let mut volume=PathBuf::from("/System/Volumes/Data");
    while let Some(arg)=args.next() { match arg.as_str() {
        "--port" => port=args.next().expect("port").parse().expect("numeric port"),
        "--volume" => volume=PathBuf::from(args.next().expect("volume path")),
        _ => panic!("Unknown option: {arg}"),
    }}
    let host=format!("127.0.0.1:{port}");
    let app=App { root:volume.canonicalize().expect("accessible data volume"), host:host.clone(), native:native_token.is_some(), jobs:Arc::default(), worker:Arc::new(Semaphore::new(3)), changes:Arc::default() };
    #[cfg(target_os="macos")]
    if app.native { println!("Storage file watcher: {}", changes::mac::start(&app.root,app.changes.clone())); }
    if app.native && app.root==Path::new("/System/Volumes/Data") {
        let warm=app.clone();
        tokio::spawn(async move { let _=storage(State(warm),Query(StorageQuery::default())).await; });
    }
    let routes=Router::new()
        .route("/",get(|| async { ([("content-type","text/html; charset=utf-8")],include_str!("../index.html")) }))
        .route("/styles.css",get(|| async { ([("content-type","text/css; charset=utf-8")],include_str!("../styles.css")) }))
        .route("/app.js",get(|| async { ([("content-type","text/javascript; charset=utf-8")],include_str!("../app.js")) }))
        .route("/api/storage",get(storage))
        .route("/api/cleanup",get(|State(app): State<App>| async move {
            if !app.native { return error(StatusCode::FORBIDDEN, "Cleanup is available only in the native dashboard."); }
            match tokio::task::spawn_blocking(cleanup::suggestions).await {
                Ok(data)=>ok(json!(data)),
                Err(_)=>error(StatusCode::SERVICE_UNAVAILABLE,"Cleanup suggestions are unavailable."),
            }
        }))
        .route("/api/cleanup/trash",post(|State(app):State<App>, headers:HeaderMap, Json(body):Json<cleanup::Removal>| async move {
            let origin=format!("http://{}",app.host);
            if !app.native || headers.get("origin").and_then(|v|v.to_str().ok())!=Some(origin.as_str()) {
                return error(StatusCode::FORBIDDEN,"Cleanup removal is available only in the native dashboard.");
            }
            match tokio::task::spawn_blocking(move ||cleanup::trash(body)).await {
                Ok(data)=>ok(json!(data)),
                Err(_)=>error(StatusCode::SERVICE_UNAVAILABLE,"Cleanup could not move the selected files."),
            }
        }).layer(axum::extract::DefaultBodyLimit::max(131_072)))
        .route("/api/delete",post(delete_permanently).layer(axum::extract::DefaultBodyLimit::max(4096)))
        .route("/api/trash",post(move_to_trash).layer(axum::extract::DefaultBodyLimit::max(4096)))
        .route("/api/metrics",get(|| async { match tokio::task::spawn_blocking(metrics::sample).await {
            Ok(data) => ok(data),
            Err(_) => error(StatusCode::SERVICE_UNAVAILABLE,"Live metrics temporarily unavailable."),
        }}))
        .with_state(app.clone())
        .layer(axum::middleware::from_fn_with_state(app, move |State(app): State<App>, req: axum::extract::Request, next: axum::middleware::Next| {
            let native_token = native_token.clone();
            async move {
            if let Some(token) = native_token {
                if req.headers().get("x-macdash-token").and_then(|v| v.to_str().ok()) != Some(token.as_str()) {
                    return error(StatusCode::FORBIDDEN, "Only the native dashboard can access this service.").into_response();
                }
            }
            if !allow(req.headers(),&app.host) { return error(StatusCode::FORBIDDEN,"This dashboard is available only on this Mac.").into_response(); }
            let mut response: Response=next.run(req).await;
            let headers=response.headers_mut();
            headers.insert("cache-control","no-store".parse().unwrap());
            headers.insert("x-content-type-options","nosniff".parse().unwrap());
            headers.insert("referrer-policy","no-referrer".parse().unwrap());
            headers.insert("cross-origin-resource-policy","same-origin".parse().unwrap());
            headers.insert("content-security-policy","default-src 'self'; style-src 'self' 'unsafe-inline'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'".parse().unwrap());
            response
            }
        }));
    let socket=tokio::net::TcpListener::bind(&host).await.expect("available loopback port");
    println!("Mac Dashboard: http://{host}");
    axum::serve(socket,routes).await.expect("HTTP server");
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn rejects_other_hosts() {
        let mut headers=HeaderMap::new();
        headers.insert("host","127.0.0.1:18438".parse().unwrap());
        assert!(allow(&headers,"127.0.0.1:18438"));
        headers.insert("origin","http://not-local.example".parse().unwrap());
        assert!(!allow(&headers,"127.0.0.1:18438"));
    }
    #[tokio::test]
    async fn stored_bytes_and_drilldown() {
        let root=std::env::temp_dir().join(format!("mac-dashboard-test-{}",std::process::id()));
        fs::create_dir_all(root.join("child")).unwrap();
        fs::write(root.join("child/sample"),vec![91u8;16_384]).unwrap();
        std::os::unix::fs::symlink("/",root.join("link")).unwrap();
        let root=root.canonicalize().unwrap();
        for invalid in ["../","/etc","link","link/etc","Mobile Documents","CloudStorage","\0"] { assert!(resolve(&root,invalid).is_err()); }
        let top=scan(&root,&root).await.unwrap();
        assert_eq!(top["path"],"");
        assert_eq!(top["entries"][0]["kind"],"folder");
        assert!(top["entries"][0]["bytes"].as_u64().unwrap() >= 16_384);
        let child=resolve(&root,"child").unwrap();
        let matched=scan(&root,&child).await.unwrap();
        assert_eq!(matched["crumbs"][1]["name"],"child");
        assert_eq!(matched["entries"][0]["name"],"sample");
        let _=fs::remove_dir_all(root);
    }
}
