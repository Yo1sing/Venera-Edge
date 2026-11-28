pub mod cache;
pub mod cookies;
pub mod history;
pub mod http;
pub mod reading_statistics;
pub mod script;
pub mod settings;
pub mod sources;
pub mod tags;
pub mod text;

#[flutter_rust_bridge::frb(init)]
pub fn init_app() {
    flutter_rust_bridge::setup_default_user_utils();
}

pub mod download;
pub mod favorites;
pub mod follow_updates;
pub mod local;

pub mod archive;
pub mod backup;
pub mod comic_queue;
pub mod media;
pub mod read_later;
