use crate::storage;
use cxx_qt::{CxxQtType, Threading};
use cxx_qt_lib::{QString, QUrl};
use serde_json::{Value as Json, json};
use std::collections::{HashMap, VecDeque};
use std::{
    pin::Pin,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
        mpsc,
    },
};

#[cxx_qt::bridge]
mod ffi {
    unsafe extern "C++" {
        include!("cxx-qt-lib/qstring.h");
        type QString = cxx_qt_lib::QString;
        include!("cxx-qt-lib/qurl.h");
        type QUrl = cxx_qt_lib::QUrl;
    }

    extern "RustQt" {
        #[qobject]
        #[qml_element]
        type Storage = super::StorageRust;
        #[qinvokable]
        fn submit(self: Pin<&mut Storage>, request: &QString) -> bool;
        #[qinvokable]
        fn poll(self: &Storage) -> QString;
        #[qinvokable]
        fn cancel(self: &Storage, id: &QString);
        #[qinvokable]
        #[cxx_name = "inspectImage"]
        fn inspect_image(self: Pin<&mut Storage>, path: &QString, request: i32, destination: bool);
        #[qsignal]
        #[cxx_name = "imageInspected"]
        fn image_inspected(self: Pin<&mut Storage>, request: i32, result: QString);
        #[qinvokable]
        #[cxx_name = "resolveIncompleteImage"]
        fn resolve_incomplete_image(&self, id: &QString, discard: bool) -> QString;
        #[qinvokable]
        #[cxx_name = "tpmAvailable"]
        fn tpm_available(&self) -> bool;
        #[qinvokable]
        #[cxx_name = "newRecoveryKey"]
        fn new_recovery_key(&self) -> QString;
        #[qinvokable]
        #[cxx_name = "saveRecoveryKey"]
        fn save_recovery_key(&self, url: &QUrl, key: &QString) -> bool;
        #[qsignal]
        #[cxx_name = "inventoryChanged"]
        fn inventory_changed(self: Pin<&mut Storage>);
    }

    impl cxx_qt::Initialize for Storage {}
    impl cxx_qt::Threading for Storage {}
}

enum JobEvent {
    Update(Json),
    Complete(Json),
}

struct Job {
    id: String,
    cancel: Arc<AtomicBool>,
    events: mpsc::Receiver<JobEvent>,
}

#[derive(Default)]
struct Jobs(VecDeque<Job>);

impl Jobs {
    fn start(&mut self, id: String) -> Option<(Arc<AtomicBool>, mpsc::Sender<JobEvent>)> {
        if id.is_empty() || self.0.iter().any(|job| job.id == id) {
            return None;
        }
        let cancel = Arc::new(AtomicBool::new(false));
        let (tx, events) = mpsc::channel();
        self.0.push_back(Job {
            id,
            cancel: cancel.clone(),
            events,
        });
        Some((cancel, tx))
    }

    // Round robin prevents a fast transfer from starving other drives. Drop
    // the receiver on completion so a late preview cannot reach the next job.
    fn poll(&mut self) -> Option<Json> {
        for _ in 0..self.0.len() {
            let job = self.0.pop_front()?;
            let (done, mut event) = match job.events.try_recv() {
                Ok(JobEvent::Update(value)) => (false, value),
                Ok(JobEvent::Complete(value)) => (true, value),
                Err(mpsc::TryRecvError::Empty) => {
                    self.0.push_back(job);
                    continue;
                }
                Err(_) => (true, json!({"error":"Storage worker stopped unexpectedly"})),
            };
            event["jobId"] = json!(job.id);
            if !done {
                self.0.push_back(job);
            }
            return Some(event);
        }
        None
    }

    fn cancel(&self, id: &str) {
        if let Some(job) = self.0.iter().find(|job| job.id == id) {
            job.cancel.store(true, Ordering::Release);
        }
    }
}

#[derive(Default)]
pub struct StorageRust {
    jobs: Mutex<Jobs>,
    tests: Arc<Mutex<storage::self_tests::History>>,
    trays: Arc<Mutex<storage::optical::Trays>>,
    incomplete: Arc<Mutex<HashMap<String, (String, String)>>>,
}

impl cxx_qt::Initialize for ffi::Storage {
    fn initialize(self: Pin<&mut Self>) {
        let qt = self.qt_thread();
        std::thread::spawn(move || {
            while !qt.is_destroyed() {
                let notify = || qt.queue(|storage| storage.inventory_changed()).is_ok();
                if let Err(error) = storage::watch_inventory(notify) {
                    eprintln!("UDisks2 monitor disconnected: {error}");
                }
                std::thread::sleep(std::time::Duration::from_secs(3));
            }
        });
    }
}

impl ffi::Storage {
    fn inspect_image(self: Pin<&mut Self>, path: &QString, request: i32, destination: bool) {
        let path = path.to_string();
        let qt = self.qt_thread();
        std::thread::spawn(move || {
            let result = if destination {
                storage::transfer::blank_image_space(&path)
                    .map(|available| json!({"availableMiB":available}))
            } else {
                storage::transfer::inspect(&path)
            }
            .unwrap_or_else(|e| json!({"error": e.to_string()}))
            .to_string();
            let _ =
                qt.queue(move |storage| storage.image_inspected(request, QString::from(&result)));
        });
    }

    fn resolve_incomplete_image(&self, id: &QString, discard: bool) -> QString {
        let Some((path, tag)) = self
            .rust()
            .incomplete
            .lock()
            .unwrap()
            .remove(&id.to_string())
        else {
            return QString::from("The incomplete image is no longer available.");
        };
        if !discard {
            return QString::default();
        }
        match storage::transfer::discard(&path, &tag) {
            Ok(()) => QString::default(),
            Err(e) => QString::from(&e.to_string()),
        }
    }

    fn tpm_available(&self) -> bool {
        storage::encryption::tpm_available()
    }

    fn new_recovery_key(&self) -> QString {
        QString::from(&storage::encryption::recovery_key().unwrap_or_default())
    }

    fn save_recovery_key(&self, url: &QUrl, key: &QString) -> bool {
        let Some(path) = url.to_local_file() else {
            return false;
        };
        url.host_or_default().is_empty()
            && storage::encryption::save_recovery_key(
                std::path::Path::new(&path.to_string()),
                key.to_string().as_bytes(),
            )
            .is_ok()
    }

    fn submit(self: Pin<&mut Self>, request: &QString) -> bool {
        let state = self.rust();
        let request = request.to_string();
        let Ok(q) = serde_json::from_str::<Json>(&request) else {
            return false;
        };
        let Some(id) = q["jobId"].as_str().map(str::to_owned) else {
            return false;
        };
        let Some((cancel, tx)) = state.jobs.lock().unwrap().start(id.clone()) else {
            return false;
        };
        let tests = state.tests.clone();
        let trays = state.trays.clone();
        let incomplete = state.incomplete.clone();
        // On thread creation failure the sender drops and poll reports a
        // disconnected job, just as it does for a worker that stops early.
        let _ = std::thread::Builder::new()
            .name(format!("drive-job-{id}"))
            .spawn(move || {
                let events = tx.clone();
                let result = storage::run_request(&q, &cancel, move |event| {
                    let _ = events.send(JobEvent::Update(event));
                });
                let message = match result {
                    Ok(mut value) => {
                        if let Some(image) = value.get_mut("incompleteImage") {
                            let image = image.take();
                            if let (Some(path), Some(tag)) =
                                (image["path"].as_str(), image["tag"].as_str())
                            {
                                incomplete
                                    .lock()
                                    .unwrap()
                                    .insert(id, (path.to_owned(), tag.to_owned()));
                                value["imagePath"] = image["path"].clone();
                            }
                        }
                        trays.lock().unwrap().observe(&mut value);
                        if let Some(drives) = value.get_mut("drives").and_then(|v| v.as_array_mut())
                        {
                            tests.lock().unwrap().observe(drives);
                        }
                        value
                    }
                    Err(e) if e.is::<storage::StaleTarget>() => json!({"staleTarget":true}),
                    Err(e) => json!({"error":e.to_string()}),
                };
                let _ = tx.send(JobEvent::Complete(message));
            });
        true
    }

    fn poll(&self) -> QString {
        self.rust()
            .jobs
            .lock()
            .unwrap()
            .poll()
            .map(|v| QString::from(&v.to_string()))
            .unwrap_or_default()
    }

    fn cancel(&self, id: &QString) {
        self.rust().jobs.lock().unwrap().cancel(&id.to_string());
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn jobs_route_progress_cancel_disconnect_and_late_previews() {
        let mut jobs = Jobs::default();
        for _ in 0..100 {
            let (a, tx) = jobs.start("a".into()).unwrap();
            let (b, other) = jobs.start("b".into()).unwrap();
            assert!(jobs.start("a".into()).is_none());
            jobs.cancel("b");
            assert!(!a.load(Ordering::Acquire) && b.load(Ordering::Acquire));
            for i in 0..10 {
                tx.send(JobEvent::Update(json!({"progress":i}))).unwrap();
            }
            drop(other);
            assert_eq!(jobs.poll().unwrap()["jobId"], "a");
            let err = jobs.poll().unwrap();
            assert_eq!(err["jobId"], "b");
            assert!(err["error"].is_string());
            tx.send(JobEvent::Complete(json!({"ok":true}))).unwrap();
            for _ in 0..9 {
                assert_eq!(jobs.poll().unwrap()["jobId"], "a");
            }
            assert_eq!(jobs.poll().unwrap()["ok"], true);
            assert!(
                tx.send(JobEvent::Update(json!({"imagePreview":[]})))
                    .is_err()
            );
            assert!(jobs.poll().is_none());
        }
    }
}
