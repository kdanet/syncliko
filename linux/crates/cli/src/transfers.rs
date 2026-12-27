//! The list of files on their way and of the last ones that are through, in files.json; and folders, which go as a zip. The same as
//! windows/src/Syncliko.Agent/Service/Transfers.cs.

use crate::api::FileInfo;
use std::collections::HashMap;
use std::fs::File;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Instant;
use syncliko_net::store::write_private;
use zip::write::SimpleFileOptions;

/// How many that are through stay in the list.
const MOST: usize = 20;

pub struct Transfers { state: PathBuf, files: Vec<FileInfo>, told: HashMap<String, Instant>, /** Folders being packed; true stops it. */ packing: HashMap<String, Arc<AtomicBool>>, /** The zip of a folder, by the id of its transfer. */ packed: HashMap<String, PathBuf> }

pub fn is_over(f: &FileInfo) -> bool { matches!(f.state.as_str(), "done" | "failed") }

impl Transfers {
    pub fn open(state: &Path) -> Transfers {
        let mut files: Vec<FileInfo> = std::fs::read(state.join("files.json")).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default();
        // The queue doesn't outlive the service.
        for f in files.iter_mut().filter(|f| !is_over(f)) { (f.state, f.error) = ("failed".into(), Some("interrupted".into())) }
        let _ = std::fs::remove_dir_all(state.join("sending"));
        Transfers { state: state.into(), files, told: HashMap::new(), packing: HashMap::new(), packed: HashMap::new() }
    }

    /// The newest first.
    pub fn list(&self) -> Vec<FileInfo> { self.files.clone() }

    /// Takes over what the network reports. True: worth telling others about; progress comes with every piece of a file, and nobody can read that fast.
    pub fn update(&mut self, mut f: FileInfo) -> Option<FileInfo> {
        let old = self.files.iter().position(|o| o.id == f.id);
        if let Some(o) = old.map(|i| &self.files[i]) {
            f.at = o.at;
            // For a folder that was packed: the folder, not its zip.
            if f.sending && o.path.is_some() { (f.path, f.name) = (o.path.clone(), o.name.clone()) }
        }
        if is_over(&f) { f.at = syncliko_net::sys::wall() as i64; self.told.remove(&f.id); if let Some(zip) = self.packed.remove(&f.id) { drop_zip(&zip) } }
        let changed = old.is_none_or(|i| self.files[i].state != f.state);
        match old { Some(i) => self.files[i] = f.clone(), None => self.files.insert(0, f.clone()) }
        if changed { self.trim(); self.save() }
        else if self.told.get(&f.id).is_some_and(|t| t.elapsed().as_millis() < 100) { return None }
        if !is_over(&f) { self.told.insert(f.id.clone(), Instant::now()); }
        Some(f)
    }

    /// Without ids: all that are through. Others stay until they are.
    pub fn forget(&mut self, ids: &[String]) { self.files.retain(|f| !is_over(f) || !ids.is_empty() && !ids.contains(&f.id)); self.save() }

    fn trim(&mut self) { let mut room = MOST; self.files.retain(|f| !is_over(f) || { let fits = room > 0; room = room.saturating_sub(1); fits }) }
    fn save(&self) { if let Err(e) = serde_json::to_vec(&self.files).map_err(io::Error::from).and_then(|b| write_private(&self.state.join("files.json"), &b)) { eprintln!("files.json: {e}") } }

    /// A folder is going to be packed: where to, and what stops it.
    pub fn pack(&mut self, id: &str, name: &str) -> (PathBuf, Arc<AtomicBool>) {
        let stop = Arc::new(AtomicBool::new(false));
        self.packing.insert(id.into(), stop.clone());
        (self.state.join("sending").join(id).join(format!("{name}.zip")), stop)
    }
    /// It is packed. False: somebody has cancelled it.
    pub fn packed(&mut self, id: &str, zip: &Path) -> bool {
        let goes = self.packing.remove(id).is_some_and(|s| !s.load(Ordering::Relaxed));
        if goes { self.packed.insert(id.into(), zip.into()); } else { drop_zip(zip) }
        goes
    }
    /// True if a folder was being packed for it.
    pub fn stop_packing(&mut self, id: &str) -> bool { self.packing.get(id).inspect(|s| s.store(true, Ordering::Relaxed)).is_some() }
}

fn drop_zip(zip: &Path) { let _ = std::fs::remove_file(zip); if let Some(p) = zip.parent() { let _ = std::fs::remove_dir(p); } }

/// Packs a folder with everything in it. Links aren't followed: they might lead anywhere.
pub fn zip_folder(folder: &Path, to: &Path, stop: &AtomicBool) -> io::Result<()> {
    let place = to.parent().ok_or(io::ErrorKind::InvalidInput)?;
    std::fs::create_dir_all(place)?;
    for p in [place.parent().unwrap_or(place), place] { std::fs::set_permissions(p, std::os::unix::fs::PermissionsExt::from_mode(0o700))? }
    let name = folder.file_name().ok_or(io::ErrorKind::InvalidInput)?.to_string_lossy().into_owned();
    let mut zip = zip::ZipWriter::new(io::BufWriter::new(File::create_new(to)?));
    let mut left = vec![(folder.to_owned(), name)];
    while let Some((path, name)) = left.pop() {
        if stop.load(Ordering::Relaxed) { return Err(io::Error::other("cancelled")) }
        let about = std::fs::symlink_metadata(&path)?;
        let plain = SimpleFileOptions::default().last_modified_time(about.modified().ok().and_then(moment).unwrap_or_default());
        if about.is_dir() {
            zip.add_directory(format!("{name}/"), plain).map_err(io::Error::other)?;
            for f in std::fs::read_dir(&path)? { let f = f?; left.push((f.path(), format!("{name}/{}", f.file_name().to_string_lossy()))) }
        } else if about.is_file() {
            let mode = std::os::unix::fs::PermissionsExt::mode(&about.permissions()) & 0o777;
            zip.start_file(name, plain.large_file(about.len() > u32::MAX as u64 / 2).unix_permissions(mode)).map_err(io::Error::other)?;
            let (mut f, mut buffer) = (File::open(&path)?, vec![0; 1 << 18]);
            loop {
                let n = io::Read::read(&mut f, &mut buffer)?;
                if n == 0 { break }
                if stop.load(Ordering::Relaxed) { return Err(io::Error::other("cancelled")) }
                io::Write::write_all(&mut zip, &buffer[..n])?;
            }
        }
    }
    zip.finish().map_err(io::Error::other)?.into_inner().map_err(|e| e.into_error())?.sync_all()
}

/// Zip knows no time zones; UTC is as good as any.
fn moment(t: std::time::SystemTime) -> Option<zip::DateTime> {
    let s = t.duration_since(std::time::UNIX_EPOCH).ok()?.as_secs() as i64;
    let (days, rest) = (s.div_euclid(86_400) + 719_468, s.rem_euclid(86_400));
    // From days to a date, after Howard Hinnant.
    let era = days.div_euclid(146_097);
    let doe = days.rem_euclid(146_097);
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let (day, month) = (doy - (153 * mp + 2) / 5 + 1, if mp < 10 { mp + 3 } else { mp - 9 });
    let year = yoe + era * 400 + i64::from(month <= 2);
    zip::DateTime::from_date_and_time(year.try_into().ok()?, month as u8, day as u8, (rest / 3_600) as u8, (rest / 60 % 60) as u8, (rest % 60) as u8).ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn file(id: &str, state: &str) -> FileInfo { FileInfo { id: id.into(), peer: "k".into(), peer_name: "Pixel".into(), name: format!("{id}.txt"), size: Some(10), bytes: 0, sending: true, state: state.into(), path: None, error: None, at: 1 } }

    #[test]
    fn a_list_that_outlives_the_service() {
        let state = std::env::temp_dir().join(format!("syncliko-files-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&state);
        std::fs::create_dir_all(state.join("sending/old")).unwrap();
        let mut t = Transfers::open(&state);
        assert!(!state.join("sending").exists());
        for i in 0..25 { t.update(file(&format!("f{i}"), "done")); }
        assert_eq!((t.list().len(), t.list()[0].id.as_str()), (20, "f24"));
        // Progress is told now and then, a change at once
        assert!(t.update(file("x", "waiting")).is_some());
        assert!(t.update(FileInfo { bytes: 1, ..file("x", "moving") }).is_some());
        assert!(t.update(FileInfo { bytes: 2, ..file("x", "moving") }).is_none());
        t.forget(&["x".into(), "f24".into()]);
        assert_eq!((t.list().len(), t.list()[0].id.as_str()), (20, "x"));
        let again = Transfers::open(&state);
        assert_eq!((again.list()[0].state.as_str(), again.list()[0].error.as_deref()), ("failed", Some("interrupted")));
        t.forget(&[]);
        assert_eq!(t.list().len(), 1);
        std::fs::remove_dir_all(state).unwrap();
    }

    #[test]
    fn folders() {
        let root = std::env::temp_dir().join(format!("syncliko-zip-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        let folder = root.join("Отчёт");
        std::fs::create_dir_all(folder.join("пусто")).unwrap();
        std::fs::write(folder.join("a.txt"), "привет").unwrap();
        std::fs::write(root.join("secret"), "no").unwrap();
        std::os::unix::fs::symlink(root.join("secret"), folder.join("link")).unwrap();
        std::os::unix::fs::symlink(&root, folder.join("loop")).unwrap();
        let to = root.join("s/1/Отчёт.zip");
        zip_folder(&folder, &to, &AtomicBool::new(false)).unwrap();
        let mut z = zip::ZipArchive::new(File::open(&to).unwrap()).unwrap();
        let mut names: Vec<String> = z.file_names().map(|n| n.unwrap().into_owned()).collect();
        names.sort();
        assert_eq!(names, ["Отчёт/", "Отчёт/a.txt", "Отчёт/пусто/"]);
        assert_eq!(io::read_to_string(z.by_name("Отчёт/a.txt").unwrap()).unwrap(), "привет");
        assert!(zip_folder(&folder, &root.join("s/2/x.zip"), &AtomicBool::new(true)).is_err());
        let day = moment(std::time::UNIX_EPOCH + std::time::Duration::from_secs(1_798_329_600)).unwrap();
        assert_eq!((day.year(), day.month(), day.day()), (2026, 12, 27));
        std::fs::remove_dir_all(root).unwrap();
    }
}
