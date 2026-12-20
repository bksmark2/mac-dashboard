//! Read-only macOS telemetry. No privileges or runtime dependencies beyond macOS.
use serde_json::{json, Value};
use std::ffi::{c_char, c_int, c_long, c_void};
use std::process::Command;
use std::ptr;
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const SYSCTL: &str = "/usr/sbin/sysctl";
const IOREG: &str = "/usr/sbin/ioreg";
type CF = *const c_void;

fn out(program: &str, args: &[&str]) -> Option<String> {
    let output = Command::new(program).args(args).output().ok()?;
    output
        .status
        .success()
        .then(|| String::from_utf8_lossy(&output.stdout).into_owned())
}

fn sysctl(key: &str) -> Option<String> {
    let value = out(SYSCTL, &["-n", key])?;
    (!value.trim().is_empty()).then(|| value.trim().to_owned())
}

fn reg(class: &str) -> Option<String> {
    out(IOREG, &["-r", "-c", class, "-d", "1", "-l"])
}

fn property<'a>(s: &'a str, key: &str) -> Option<&'a str> {
    let marker = format!("\"{key}\"");
    let value = s
        .split_once(&marker)?
        .1
        .trim_start()
        .strip_prefix('=')?
        .trim_start();
    value.split([',', '}', '\n', '\r']).next().map(str::trim)
}

fn num(s: &str, k: &str) -> Option<u64> {
    property(s, k)?.parse().ok()
}

fn rounded(n: f64) -> f64 {
    (n * 10.0).round() / 10.0
}

struct Hardware {
    model: Option<String>,
    chip: Option<String>,
    os: Option<String>,
    memory: Option<u64>,
    nominal_cpu_hz: Option<u64>,
    boot: Option<f64>,
}

fn hardware() -> &'static Hardware {
    static HW: OnceLock<Hardware> = OnceLock::new();
    HW.get_or_init(|| Hardware {
        model: sysctl("hw.model"),
        chip: sysctl("machdep.cpu.brand_string"),
        os: out("/usr/bin/sw_vers", &["-productVersion"]).map(|v| format!("macOS {}", v.trim())),
        memory: sysctl("hw.memsize").and_then(|v| v.parse().ok()),
        // Where available this is a hardware specification, not a live clock.
        nominal_cpu_hz: sysctl("hw.cpufrequency").and_then(|v|v.parse::<u64>().ok()).filter(|v|*v>0),
        boot: sysctl("kern.boottime").and_then(|v| {
            v.split_once("sec =")?
                .1
                .trim()
                .split(',')
                .next()?
                .parse()
                .ok()
        }),
    })
}

unsafe extern "C" {
    fn mach_host_self() -> u32;
    fn host_statistics(host: u32, flavor: c_int, info: *mut c_int, count: *mut u32) -> c_int;
}

fn cpu_ticks() -> Option<[u32; 4]> {
    static HOST: OnceLock<u32> = OnceLock::new();
    let mut buffer = [0u32; 4];
    let mut count = 4;
    // HOST_CPU_LOAD_INFO returns user, system, idle, nice cumulative ticks.
    let host = *HOST.get_or_init(|| unsafe { mach_host_self() });
    let rv = unsafe { host_statistics(host, 3, buffer.as_mut_ptr().cast(), &mut count) };
    (rv == 0 && count == 4).then_some(buffer)
}

fn core_ticks() -> Option<Vec<[u32; 4]>> {
    unsafe extern "C" {
        fn host_processor_info(host: u32, flavor: c_int, processors: *mut u32, data: *mut *mut c_int, count: *mut u32) -> c_int;
        fn mach_vm_deallocate(task: u32, address: u64, length: u64) -> c_int;
    }
    static HOST: OnceLock<u32> = OnceLock::new();
    let host = *HOST.get_or_init(|| unsafe { mach_host_self() });
    let (mut processors, mut count) = (0u32, 0u32);
    let mut buffer: *mut c_int = ptr::null_mut();
    let status = unsafe { host_processor_info(host, 2, &mut processors, &mut buffer, &mut count) };
    if status != 0 || buffer.is_null() { return None; }
    let result = if processors > 0 && processors <= 512 && count == processors * 4 {
        let ticks = unsafe { std::slice::from_raw_parts(buffer, count as usize) };
        Some(ticks.chunks_exact(4).map(|c| [c[0] as u32,c[1] as u32,c[2] as u32,c[3] as u32]).collect())
    } else { None };
    unsafe { mach_vm_deallocate(mach_task_self_, buffer as u64, u64::from(count) * std::mem::size_of::<c_int>() as u64); }
    result
}

fn classify_cores(tree: &str, count: usize) -> Option<Vec<&'static str>> {
    if count == 0 || count > 512 { return None; }
    let mut cores = vec![None;count];
    for record in tree.split("+-o ").skip(1) {
        let node = record.split_whitespace().next().unwrap_or("");
        if !node.strip_prefix("cpu").and_then(|n|n.split_once('@')).is_some_and(|(n,_)|n.parse::<usize>().is_ok()) { continue; }
        let id = num(record,"logical-cpu-id")? as usize;
        let kind = match property(record,"cluster-type")? {
            "<\"E\">" => "Efficiency",
            "<\"P\">" => "Performance",
            _ => return None,
        };
        let slot=cores.get_mut(id)?;
        if slot.replace(kind).is_some() { return None; }
    }
    cores.into_iter().collect()
}
fn core_types(count: usize) -> Option<&'static Vec<&'static str>> {
    static TOPOLOGY: OnceLock<Option<Vec<&'static str>>> = OnceLock::new();
    TOPOLOGY.get_or_init(|| {
        // Only report the two-class mapping where both kernel totals corroborate
        // the logical CPU IDs from IODeviceTree. A new chip can expose new classes.
        if sysctl("hw.nperflevels")?.as_str()!="2" {return None;}
        let tree=out(IOREG,&["-p","IODeviceTree","-n","cpus","-r","-d","2","-l"])?;
        let kinds = classify_cores(&tree,count)?;
        for i in 0..2 {
            let name=sysctl(&format!("hw.perflevel{i}.name"))?;
            let n=sysctl(&format!("hw.perflevel{i}.logicalcpu"))?.parse::<usize>().ok()?;
            if !["Efficiency","Performance"].contains(&name.as_str())
                || kinds.iter().filter(|kind|**kind==name).count()!=n {return None;}
        }
        Some(kinds)
    }).as_ref().filter(|types|types.len()==count)
}

fn utilization(new: [u32;4], old: [u32;4]) -> Option<f64> {
    let ticks: [u64;4] = std::array::from_fn(|i|new[i].wrapping_sub(old[i]) as u64);
    let total = ticks.iter().sum::<u64>();
    (total > 0).then(|| rounded((total - ticks[2]) as f64 * 100.0 / total as f64))
}

#[derive(Clone,Copy)]
struct ProcessCounts { total: u64, running: u64, threads: u64 }

fn parse_process_counts(output: &str) -> Option<ProcessCounts> {
    let line=output.lines().find_map(|line|line.strip_prefix("Processes:"))?;
    let count = |label| line.split(',').find_map(|part| {
        let mut words=part.split_whitespace();
        let value=words.next()?;
        (words.next()?==label).then(||value.parse::<u64>().ok()).flatten()
    });
    let result=ProcessCounts{total:count("total")?,running:count("running")?,threads:count("threads")?};
    (result.total>0 && result.running<=result.total && result.threads>=result.total).then_some(result)
}
fn processes() -> Option<ProcessCounts> {
    // Summary only. No process rows, command lines or arguments.
    parse_process_counts(&out("/usr/bin/top",&["-l","1","-n","0"])?)
}

#[derive(Default,serde::Serialize)]
struct MemoryDetails {
    used: Option<u64>, free: Option<u64>, wired: Option<u64>, compressed: Option<u64>,
    cached: Option<u64>, purgeable: Option<u64>, swap_used: Option<u64>,
    pressure: Option<&'static str>, page_size: Option<u64>,
}
fn parse_vm_stat(v:&str) -> Option<MemoryDetails> {
    let size=v.lines().next()?.split_once("page size of ")?.1.split_whitespace().next()?.parse::<u64>().ok()?;
    let pages = |key| -> Option<u64> {
        v.lines().filter_map(|line|line.split_once(':')).find(|(k,_)|*k==key)?
            .1.trim().trim_end_matches('.').parse().ok()
    };
    let bytes=|key| pages(key).and_then(|n|n.checked_mul(size));
    let used=(|| {
        let resident=pages("Pages active")?+pages("Pages inactive")?+pages("Pages wired down")?
            +pages("Pages occupied by compressor")?+pages("Pages speculative")?;
        let reclaimable=pages("Pages purgeable")?+pages("File-backed pages")?;
        resident.saturating_sub(reclaimable).checked_mul(size)
    })();
    Some(MemoryDetails{ used,free:bytes("Pages free"),wired:bytes("Pages wired down"),
        compressed:bytes("Pages occupied by compressor"),cached:bytes("File-backed pages"),
        purgeable:bytes("Pages purgeable"),page_size:Some(size),..MemoryDetails::default() })
}
fn memory() -> MemoryDetails {
    let mut m=out("/usr/bin/vm_stat",&[]).and_then(|v|parse_vm_stat(&v)).unwrap_or_default();
    m.swap_used=(|| {
        let v=sysctl("vm.swapusage")?;
        let data=v.split_once("used")?.1.trim_start().strip_prefix('=')?.split_whitespace().next()?;
        let factor=match data.as_bytes().last()? {b'K'=>1024_f64,b'M'=>1024_f64.powi(2),b'G'=>1024_f64.powi(3),b'T'=>1024_f64.powi(4),_=>return None};
        Some((factor*data[..data.len()-1].parse::<f64>().ok()?) as u64)
    })();
    m.pressure=match sysctl("kern.memorystatus_vm_pressure_level").as_deref() {
        Some("1")=>Some("Normal"),Some("2")=>Some("Warning"),Some("4")=>Some("Critical"),_=>None,
    };
    m
}

fn battery() -> (Option<f64>, Option<&'static str>, Option<u64>) {
    let Some(s) = reg("AppleSmartBattery") else {
        return (None, None, None);
    };
    // Top-level keys only: BatteryData also has several identically named entries.
    let find = |key: &str| {
        let marker = format!("\"{key}\"");
        s.lines()
            .find(|line| line.trim_start().starts_with(&marker))
            .and_then(|line| line.split_once('='))
            .map(|(_, value)| value.trim())
    };
    let charge = find("CurrentCapacity")
        .and_then(|v| v.parse::<f64>().ok())
        .zip(find("MaxCapacity").and_then(|v| v.parse::<f64>().ok()))
        .and_then(|(a, b)| (b > 0.0).then(|| rounded(100.0 * a / b).clamp(0.0, 100.0)));
    let state = match (
        find("FullyCharged"),
        find("IsCharging"),
        find("ExternalConnected"),
    ) {
        (Some("Yes"), _, _) => Some("Charged"),
        (_, Some("Yes"), _) => Some("Charging"),
        (_, _, Some("Yes")) => Some("Plugged in"),
        (_, _, Some("No")) => Some("On battery"),
        _ => None,
    };
    (
        charge,
        state,
        find("CycleCount").and_then(|v| v.parse().ok()),
    )
}

#[derive(serde::Serialize)]
struct NetworkDetails { name: String, mtu: Option<u64>, bytes: [u64;2], packets: [Option<u64>;2], errors: [Option<u64>;2] }
fn network_row(name:&str, output:&str) -> Option<NetworkDetails> {
    let p=output.lines().map(|l|l.split_whitespace().collect::<Vec<_>>()).find(|fields|
        fields.len()>=10 && fields[0].trim_end_matches('*')==name && fields[2].starts_with("<Link#"))?;
    let end=p.len();
    Some(NetworkDetails{name:name.to_owned(),mtu:p[1].parse().ok(),
        bytes:[p[end-5].parse().ok()?,p[end-2].parse().ok()?],
        packets:[p[end-7].parse().ok(),p[end-4].parse().ok()],
        errors:[p[end-6].parse().ok(),p[end-3].parse().ok()]})
}
fn network() -> Option<NetworkDetails> {
    let route=out("/sbin/route",&["-n","get","default"]).or_else(||out("/sbin/route",&["-n","get","-inet6","default"]))?;
    let name=route.lines().find_map(|l|l.trim().strip_prefix("interface:"))?.trim();
    network_row(name,&out("/usr/sbin/netstat",&["-ibn"])?)
}

#[derive(Default,serde::Serialize)]
struct DiskDetails { used:Option<u64>, capacity:Option<u64>, available:Option<u64>, filesystem:Option<String>,
    bytes:Option<[u64;2]>, operations:Option<[u64;2]>, device_count:Option<u64> }
fn disk() -> DiskDetails {
    let mut details=DiskDetails::default();
    let mut st=std::mem::MaybeUninit::<libc::statfs>::uninit();
    if unsafe{libc::statfs(c"/System/Volumes/Data".as_ptr(),st.as_mut_ptr())}==0 {
        let st=unsafe{st.assume_init()};
        let size=u64::from(st.f_bsize);
        details.used=Some(size*st.f_blocks.saturating_sub(st.f_bfree));
        details.capacity=Some(size*st.f_blocks);
        details.available=Some(size*st.f_bavail);
        details.filesystem=unsafe{std::ffi::CStr::from_ptr(st.f_fstypename.as_ptr())}.to_str().ok().map(str::to_uppercase);
    }
    if let Some(text)=reg("IOBlockStorageDriver") {
        let (mut bytes,mut ops,mut devices,mut op_devices)=([0u64;2],[0u64;2],0u64,0u64);
        for line in text.lines() {
            if let (Some(r),Some(w))=(num(line,"Bytes (Read)"),num(line,"Bytes (Write)")) {
                bytes=[bytes[0].saturating_add(r),bytes[1].saturating_add(w)];
                devices+=1;
                if let (Some(r),Some(w))=(num(line,"Operations (Read)"),num(line,"Operations (Write)")) {
                    ops=[ops[0].saturating_add(r),ops[1].saturating_add(w)];
                    op_devices+=1;
                }
            }
        }
        if devices>0 { details.bytes=Some(bytes);details.device_count=Some(devices); }
        if op_devices>0 && op_devices==devices { details.operations=Some(ops); }
    }
    details
}

#[derive(Default,serde::Serialize)]
struct GpuDetails {
    cores: Option<u64>,
    renderer: Option<u64>,
    tiler: Option<u64>,
}

fn gpu_core_count() -> Option<u64> {
    static COUNT: OnceLock<Option<u64>> = OnceLock::new();
    *COUNT.get_or_init(|| {
        let report=out("/usr/sbin/system_profiler",&["-json","SPDisplaysDataType"])?;
        let report:Value=serde_json::from_str(&report).ok()?;
        let mut devices=report.get("SPDisplaysDataType")?.as_array()?.iter();
        let card=devices.next()?;
        if devices.next().is_some() {return None;}
        let cores=card.get("sppci_cores")?;
        cores.as_u64().or_else(||cores.as_str()?.parse().ok()).filter(|n|*n>0)
    })
}

fn gpu() -> (Option<u64>,GpuDetails) {
    let stats=reg("IOAccelerator");
    let reading=|key| stats.as_ref().and_then(|s|num(s,key)).filter(|n|*n<=100);
    (reading("Device Utilization %"),GpuDetails {
        cores:gpu_core_count(),
        renderer:reading("Renderer Utilization %"),
        tiler:reading("Tiler Utilization %"),
    })
}

#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {
    fn CFStringCreateWithCString(alloc: CF, s: *const c_char, encoding: u32) -> CF;
    fn CFArrayGetCount(array: CF) -> c_long;
    fn CFArrayGetValueAtIndex(array: CF, index: c_long) -> CF;
    fn CFStringGetCString(s: CF, buf: *mut c_char, size: c_long, encoding: u32) -> u8;
    fn CFGetTypeID(o: CF) -> usize;
    fn CFStringGetTypeID() -> usize;
    fn CFRelease(o: CF);
}
#[link(name = "IOKit", kind = "framework")]
unsafe extern "C" {
    fn IOHIDEventSystemClientCreate(alloc: CF) -> CF;
    fn IOHIDEventSystemClientCopyServices(client: CF) -> CF;
    fn IOHIDServiceClientCopyProperty(service: CF, key: CF) -> CF;
    fn IOHIDServiceClientCopyEvent(service: CF, ty: c_int, matching: c_long, options: c_long)
        -> CF;
    fn IOHIDEventGetFloatValue(event: CF, field: u32) -> f64;
    fn IOServiceMatching(name: *const c_char) -> CF;
    fn IOServiceGetMatchingService(port: u32, matching: CF) -> u32;
    fn IOServiceOpen(service: u32, task: u32, ty: u32, connection: *mut u32) -> c_int;
    fn IOObjectRelease(object: u32) -> c_int;
    fn IOServiceClose(connection: u32) -> c_int;
    fn IOConnectCallStructMethod(
        connection: u32,
        selector: u32,
        input: CF,
        input_size: usize,
        output: *mut c_void,
        output_size: *mut usize,
    ) -> c_int;
}

struct OwnedCf(CF);
impl OwnedCf {
    fn new(raw: CF) -> Option<Self> {
        (!raw.is_null()).then(|| Self(raw))
    }
}
impl Drop for OwnedCf {
    fn drop(&mut self) {
        unsafe { CFRelease(self.0) };
    }
}

fn sensors() -> Option<(Option<f64>, Option<f64>)> {
    const UTF8: u32 = 0x0800_0100;
    let client = OwnedCf::new(unsafe { IOHIDEventSystemClientCreate(ptr::null()) })?;
    let key =
        OwnedCf::new(unsafe { CFStringCreateWithCString(ptr::null(), c"Product".as_ptr(), UTF8) })?;
    let services = OwnedCf::new(unsafe { IOHIDEventSystemClientCopyServices(client.0) })?;
    let mut x: [Option<f64>; 2] = [None, None];
    let stype = unsafe { CFStringGetTypeID() };
    for j in 0..unsafe { CFArrayGetCount(services.0) } {
        let service = unsafe { CFArrayGetValueAtIndex(services.0, j) };
        let Some(prod) = OwnedCf::new(unsafe { IOHIDServiceClientCopyProperty(service, key.0) })
        else {
            continue;
        };
        if unsafe { CFGetTypeID(prod.0) } != stype {
            continue;
        }
        let mut buf = [0i8; 128];
        if unsafe { CFStringGetCString(prod.0, buf.as_mut_ptr(), buf.len() as c_long, UTF8) } == 0 {
            continue;
        }
        let label = unsafe { std::ffi::CStr::from_ptr(buf.as_ptr()) }.to_bytes();
        let idx = if label
            .strip_prefix(b"PMU tdie")
            .is_some_and(|tail| !tail.is_empty() && tail.iter().all(u8::is_ascii_digit))
        {
            0
        } else if label.starts_with(b"gas gauge battery") {
            1
        } else {
            continue;
        };
        let Some(event) = OwnedCf::new(unsafe { IOHIDServiceClientCopyEvent(service, 15, 0, 0) })
        else {
            continue;
        };
        let n = unsafe { IOHIDEventGetFloatValue(event.0, 15 << 16) };
        if (-20.0..=140.0).contains(&n) {
            x[idx] = Some(x[idx].map_or(n, |previous| previous.max(n)));
        }
    }
    Some((x[0].map(rounded), x[1].map(rounded)))
}

// AppleSMC's optional read-only fan telemetry. Never write SMC keys.
#[repr(C)]
#[derive(Clone, Copy, Default)]
struct SmcVersion {
    major: u8,
    minor: u8,
    build: u8,
    reserved: u8,
    release: u16,
}
#[repr(C)]
#[derive(Clone, Copy, Default)]
struct SmcLimits {
    version: u16,
    length: u16,
    cpu: u32,
    gpu: u32,
    memory: u32,
}
#[repr(C)]
#[derive(Clone, Copy, Default)]
struct SmcKey {
    size: u32,
    kind: u32,
    attributes: u8,
}
#[repr(C)]
#[derive(Clone, Copy, Default)]
struct SmcData {
    key: u32,
    version: SmcVersion,
    limits: SmcLimits,
    info: SmcKey,
    result: u8,
    status: u8,
    command: u8,
    data: u32,
    bytes: [u8; 32],
}
struct SmcConnection(u32);
impl Drop for SmcConnection {
    fn drop(&mut self) {
        unsafe { IOServiceClose(self.0) };
    }
}
unsafe extern "C" {
    static mach_task_self_: u32;
}

impl SmcConnection {
    fn open() -> Option<Self> {
        let find = |name: &std::ffi::CStr| unsafe {
            let spec = IOServiceMatching(name.as_ptr());
            if spec.is_null() {
                0
            } else {
                IOServiceGetMatchingService(0, spec)
            }
        };
        let mut service = find(c"AppleSMC");
        if service == 0 {
            service = find(c"AppleSMCKeysEndpoint");
        }
        if service == 0 {
            return None;
        }
        let mut connection = 0;
        let result = unsafe {
            let code = IOServiceOpen(service, mach_task_self_, 0, &mut connection);
            IOObjectRelease(service);
            code
        };
        (result == 0 && connection != 0).then_some(Self(connection))
    }
    fn call(&self, input: &SmcData) -> Option<SmcData> {
        let mut output = SmcData::default();
        let size = std::mem::size_of::<SmcData>();
        if size != 80 {
            return None;
        }
        let mut out_size = size;
        let result = unsafe {
            IOConnectCallStructMethod(
                self.0,
                2,
                (input as *const SmcData).cast(),
                size,
                (&mut output as *mut SmcData).cast(),
                &mut out_size,
            )
        };
        (result == 0 && out_size == size && output.result == 0).then_some(output)
    }
    fn read(&self, key: [u8; 4]) -> Option<f64> {
        let mut input = SmcData {
            key: u32::from_be_bytes(key),
            command: 9,
            ..Default::default()
        };
        let meta = self.call(&input)?.info;
        if meta.size == 0 || meta.size > 32 {
            return None;
        }
        input.info.size = meta.size;
        input.command = 5;
        let v = self.call(&input)?.bytes;
        match (&meta.kind.to_be_bytes(), meta.size) {
            (b"flt ", 4) => Some(f32::from_le_bytes(v[..4].try_into().ok()?) as f64),
            (b"fpe2", 2) => Some(u16::from_be_bytes(v[..2].try_into().ok()?) as f64 / 4.0),
            (b"ui8 ", 1) => Some(v[0] as f64),
            _ => None,
        }
    }
}

fn fans() -> Option<Vec<Option<u32>>> {
    let smc = SmcConnection::open()?;
    let count = smc.read(*b"FNum")? as usize;
    if count == 0 || count > 9 {
        return None;
    }
    Some(
        (0..count)
            .map(|i| {
                smc.read([b'F', b'0' + i as u8, b'A', b'c'])
                    .filter(|n| (0.0..=20000.0).contains(n))
                    .map(|n| n.round() as u32)
            })
            .collect(),
    )
}

#[link(name = "Foundation", kind = "framework")]
unsafe extern "C" {}
#[link(name = "objc")]
unsafe extern "C" {
    fn objc_getClass(name: *const c_char) -> CF;
    fn sel_registerName(name: *const c_char) -> CF;
    fn objc_msgSend();
}
fn thermal() -> Option<&'static str> {
    // Foundation's documented NSProcessInfo.thermalState values.
    unsafe {
        let get: unsafe extern "C" fn(CF, CF) -> CF =
            std::mem::transmute(objc_msgSend as unsafe extern "C" fn());
        let num: unsafe extern "C" fn(CF, CF) -> c_long =
            std::mem::transmute(objc_msgSend as unsafe extern "C" fn());
        let class = objc_getClass(c"NSProcessInfo".as_ptr());
        if class.is_null() {
            return None;
        }
        let p = get(class, sel_registerName(c"processInfo".as_ptr()));
        if p.is_null() {
            return None;
        }
        match num(p, sel_registerName(c"thermalState".as_ptr())) {
            0 => Some("Nominal"),
            1 => Some("Fair"),
            2 => Some("Serious"),
            3 => Some("Critical"),
            _ => None,
        }
    }
}

#[derive(Default)]
struct State {
    cpu: Option<[u32; 4]>,
    cores: Option<Vec<[u32;4]>>,
    processes: Option<(Instant,Option<ProcessCounts>)>,
    net: Option<(String, [u64; 2])>,
    disk: Option<[u64; 2]>,
    disk_operations: Option<[u64; 2]>,
    disk_device_count: Option<u64>,
    last: Option<(Instant, Value)>,
}

fn rate(a: Option<[u64; 2]>, b: Option<[u64; 2]>, e: f64) -> Option<[u64; 2]> {
    if e <= 0.0 {
        return None;
    }
    let (a, b) = (a?, b?);
    Some([
        (a[0].checked_sub(b[0])? as f64 / e).round() as u64,
        (a[1].checked_sub(b[1])? as f64 / e).round() as u64,
    ])
}

pub fn sample() -> Value {
    static STATE: OnceLock<Mutex<State>> = OnceLock::new();
    let mut s = STATE
        .get_or_init(|| Mutex::new(State::default()))
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    let now = Instant::now();
    if let Some((last, v)) = &s.last {
        if now.duration_since(*last) < Duration::from_secs(1) {
            return v.clone();
        }
    }
    let elapsed = s
        .last
        .as_ref()
        .map(|l| now.duration_since(l.0).as_secs_f64())
        .unwrap_or_default();
    let current = cpu_ticks();
    let cpu = current.zip(s.cpu).and_then(|(a,b)|utilization(a,b));
    s.cpu = current;
    let ticks = core_ticks();
    let cores = ticks.as_ref().map(|current| {
        current.iter().enumerate().map(|(i,a)|s.cores.as_ref().and_then(|previous|previous.get(i)).and_then(|b|utilization(*a,*b))).collect::<Vec<_>>()
    });
    let core_count = ticks.as_ref().map(Vec::len);
    s.cores = ticks;
    if s.processes.is_none_or(|(last,_)|now.duration_since(last)>=Duration::from_secs(5)) {
        s.processes = Some((now,processes()));
    }
    let process_counts = s.processes.and_then(|(_,reading)|reading);
    let net=network();
    let net_rate=net.as_ref().zip(s.net.as_ref()).filter(|(a,b)|a.name==b.0)
        .and_then(|(a,b)|rate(Some(a.bytes),Some(b.1),elapsed));
    let interface=net.as_ref().map(|x|x.name.clone());
    s.net=net.as_ref().map(|n|(n.name.clone(),n.bytes));
    let disk=disk();
    let same_devices=disk.device_count==s.disk_device_count;
    let disk_rate=same_devices.then(||rate(disk.bytes,s.disk,elapsed)).flatten();
    let op_rate=same_devices.then(||rate(disk.operations,s.disk_operations,elapsed)).flatten();
    s.disk=disk.bytes;
    s.disk_operations=disk.operations;
    s.disk_device_count=disk.device_count;
    let t = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs_f64())
        .ok();
    let hw = hardware();
    let memory=memory();
    let (gpu,gpu_details)=gpu();
    let (charge, battery_state, cycles) = battery();
    let (soc_temp, battery_temp) = sensors().unwrap_or_default();
    let fan_rpms = fans();
    let fan_rpm = fan_rpms
        .as_ref()
        .and_then(|v| v.iter().flatten().copied().max());
    let v = json!({
        "cpu":cpu, "cpu_cores":cores, "core_count":core_count, "core_types":core_count.and_then(core_types),
        "process_count":process_counts.map(|p|p.total), "runnable_count":process_counts.map(|p|p.running),
        "thread_count":process_counts.map(|p|p.threads), "nominal_cpu_hz":hw.nominal_cpu_hz, "gpu":gpu, "gpu_details":gpu_details, "memory_used":memory.used, "memory_total":hw.memory, "swap_used":memory.swap_used, "memory_details":memory,
        "battery":charge, "battery_state":battery_state, "battery_temp":battery_temp, "battery_cycles":cycles,
        "soc_temp":soc_temp, "fan_rpm":fan_rpm, "fan_rpms":fan_rpms, "thermal":thermal(),
        "rx":net_rate.map(|r|r[0]), "tx":net_rate.map(|r|r[1]), "network_interface":interface, "network_details":net,
        "disk_used":disk.used, "disk_total":disk.capacity, "disk_details":disk, "disk_operations_rate":op_rate,
        "disk_read":disk_rate.map(|r|r[0]), "disk_write":disk_rate.map(|r|r[1]),
        "uptime":t.zip(hw.boot).map(|(now,boot)|(now-boot).max(0.0) as u64),
        "sampled_at":t, "model":hw.model, "os":hw.os, "chip":hw.chip
    });
    s.last = Some((now, v.clone()));
    v
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn topology_uses_logical_ids_not_registry_order() {
        let tree = "+-o cpus \n +-o cpu1@100 \n \"logical-cpu-id\" = 1\n \"cluster-type\" = <\"P\">\n +-o cpu0@0 \n \"cluster-type\" = <\"E\">\n \"logical-cpu-id\" = 0\n";
        assert_eq!(classify_cores(tree,2),Some(vec!["Efficiency","Performance"]));
        assert_eq!(classify_cores(tree,3),None);
        assert_eq!(classify_cores(&tree.replace("<\"P\">","<\"?\">"),2),None);
    }
    #[test]
    fn registry_parser_and_rate() {
        let n=network_row("en0","en0 1500 <Link#3> 10 1 800 20 2 900 0").unwrap();
        assert_eq!(n.bytes,[800,900]);
        assert_eq!(n.packets,[Some(10),Some(20)]);
        assert_eq!(n.errors,[Some(1),Some(2)]);
        let vm=parse_vm_stat("Mach Virtual Memory Statistics: (page size of 16384 bytes)\nPages free: 2.\nPages wired down: 3.").unwrap();
        assert_eq!(vm.free,Some(32768));
        assert_eq!(vm.wired,Some(49152));
        assert_eq!(vm.compressed,None);
        let p=parse_process_counts("Processes: 810 total, 3 running, 807 sleeping, 3728 threads").unwrap();
        assert_eq!((p.total,p.running,p.threads),(810,3,3728));
        assert!(parse_process_counts("Processes: 50 total, 1 running").is_none());
        assert_eq!(utilization([20,5,75,0],[0;4]),Some(25.0));
        assert_eq!(utilization([0;4],[0;4]),None);
        assert_eq!(utilization([1,0,2,0],[u32::MAX,0,0,0]),Some(50.0));
        assert_eq!(
            num(
                " \"Stat\"={\"Device Utilization %\"=42,\"X\"=3}",
                "Device Utilization %"
            ),
            Some(42)
        );
        assert_eq!(rate(Some([10, 22]), Some([4, 12]), 2.0), Some([3, 5]));
        assert_eq!(rate(Some([2, 4]), Some([3, 3]), 1.0), None);
    }
}
