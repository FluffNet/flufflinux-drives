use crate::storage;
use cxx_qt::{CxxQtType, Threading};
use cxx_qt_lib::{QString, QUrl};
use serde_json::json;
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
        fn cancel(self: &Storage);
        #[qinvokable]
        #[cxx_name = "inspectImage"]
        fn inspect_image(self: Pin<&mut Storage>, path: &QString, request: i32);
        #[qsignal]
        #[cxx_name = "imageInspected"]
        fn image_inspected(self: Pin<&mut Storage>, request: i32, result: QString);
        #[qinvokable]
        #[cxx_name = "discardIncompleteImage"]
        fn discard_incomplete_image(&self) -> QString;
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

#[derive(Default)]
pub struct StorageRust {
    running: AtomicBool,
    cancel: Arc<AtomicBool>,
    tests: Arc<Mutex<storage::self_tests::History>>,
    trays: Arc<Mutex<storage::optical::Trays>>,
    results: Mutex<Option<mpsc::Receiver<(bool, String)>>>,
    incomplete: Arc<Mutex<Option<(String, String)>>>,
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
    fn inspect_image(self: Pin<&mut Self>, path: &QString, request: i32) {
        let path = path.to_string();
        let qt = self.qt_thread();
        std::thread::spawn(move || {
            let result = storage::transfer::inspect(&path)
                .unwrap_or_else(|e| json!({"error": e.to_string()}))
                .to_string();
            let _ =
                qt.queue(move |storage| storage.image_inspected(request, QString::from(&result)));
        });
    }

    fn discard_incomplete_image(&self) -> QString {
        let Some((path, tag)) = self.rust().incomplete.lock().unwrap().take() else {
            return QString::from("The incomplete image is no longer available.");
        };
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
        if state.running.swap(true, Ordering::AcqRel) {
            return false;
        }
        state.cancel.store(false, Ordering::Release);
        let cancel = state.cancel.clone();
        let tests = state.tests.clone();
        let trays = state.trays.clone();
        let incomplete = state.incomplete.clone();
        let (tx, rx) = mpsc::channel();
        *state.results.lock().unwrap() = Some(rx);
        let request = request.to_string();
        std::thread::spawn(move || {
            let events = tx.clone();
            let result = storage::run(&request, &cancel, move |event| {
                let _ = events.send((false, event.to_string()));
            });
            let message = match result {
                Ok(mut value) => {
                    if let Some(image) = value.get_mut("incompleteImage") {
                        let image = image.take();
                        if let (Some(path), Some(tag)) =
                            (image["path"].as_str(), image["tag"].as_str())
                        {
                            *incomplete.lock().unwrap() = Some((path.to_owned(), tag.to_owned()));
                            value["imagePath"] = image["path"].clone();
                        }
                    }
                    trays.lock().unwrap().observe(&mut value);
                    if let Some(drives) = value.get_mut("drives").and_then(|v| v.as_array_mut()) {
                        tests.lock().unwrap().observe(drives);
                    }
                    value
                }
                Err(e) if e.is::<storage::StaleTarget>() => json!({"staleTarget":true}),
                Err(e) => json!({"error":e.to_string()}),
            };
            let _ = tx.send((true, message.to_string()));
        });
        true
    }

    fn poll(&self) -> QString {
        let state = self.rust();
        let mut lock = state.results.lock().unwrap();
        let Some(rx) = lock.as_ref() else {
            return QString::default();
        };
        let (done, s) = match rx.try_recv() {
            Ok(s) => s,
            Err(mpsc::TryRecvError::Empty) => return QString::default(),
            Err(_) => (
                true,
                json!({"error":"Storage worker stopped unexpectedly"}).to_string(),
            ),
        };
        if done {
            *lock = None;
            state.running.store(false, Ordering::Release);
        }
        QString::from(s.as_str())
    }

    fn cancel(&self) {
        self.rust().cancel.store(true, Ordering::Release);
    }
}
