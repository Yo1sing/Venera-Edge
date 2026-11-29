use crate::api::{
    cookies::{CookieStore, StoredCookie},
    http::{HttpHeader, SourceHttpOptions},
};
use anyhow::{anyhow, ensure, Context as _, Result};
use rquickjs::{Context, Ctx, FromJs, Function, Runtime};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    cell::RefCell,
    collections::HashMap,
    io::Write,
    path::PathBuf,
    rc::Rc,
    sync::{
        atomic::{AtomicBool, AtomicU64, Ordering},
        mpsc, Arc, Mutex, OnceLock,
    },
    time::{Duration, Instant},
};

#[derive(Clone, Serialize, Deserialize)]
pub struct Options {
    #[serde(default)]
    pub worker_depth: u32,
    #[serde(default)]
    pub validation: bool,
    /// Source readability workers must observe the network without changing
    /// the HTTP entries used by the reader, including requests inside hooks.
    #[serde(skip)]
    pub probe: bool,
    pub data_path: String,
    pub version: String,
    pub locale: String,
    pub platform: String,
    pub user_agent: String,
    #[serde(default)]
    pub cloudflare_user_agent: String,
    pub http: crate::api::http::HttpOptions,
}

impl Options {
    fn cookie_path(&self) -> String {
        PathBuf::from(&self.data_path)
            .join("cookie.db")
            .to_string_lossy()
            .into_owned()
    }
}

type Reply = mpsc::SyncSender<Result<String>>;
enum Command {
    Eval(String, Reply),
    CancelImage(String),
    PrepareSource(String, Reply),
    Configure(Box<Options>, Reply),
    Settle(u64, Result<Value>),
    Wake,
}

pub struct Engine {
    pub(crate) local_root: std::sync::RwLock<Option<String>>,
    commands: mpsc::Sender<Command>,
    closed: Arc<AtomicBool>,
    pub events: tokio::sync::Mutex<tokio::sync::mpsc::Receiver<String>>,
    event_sender: tokio::sync::mpsc::Sender<String>,
    options: Mutex<Options>,
    stopped: tokio::sync::watch::Receiver<bool>,
    source_locks: Mutex<HashMap<String, Arc<tokio::sync::RwLock<()>>>>,
    pub(crate) source_management: Mutex<Option<crate::sources::Shared>>,
}

fn platform_replies() -> &'static Mutex<HashMap<u64, mpsc::Sender<Command>>> {
    static REPLIES: OnceLock<Mutex<HashMap<u64, mpsc::Sender<Command>>>> = OnceLock::new();
    REPLIES.get_or_init(Default::default)
}

type NativePlatformReply = tokio::sync::oneshot::Sender<Result<Value>>;
fn native_platform_replies() -> &'static Mutex<HashMap<u64, NativePlatformReply>> {
    static REPLIES: OnceLock<Mutex<HashMap<u64, NativePlatformReply>>> = OnceLock::new();
    REPLIES.get_or_init(Default::default)
}

fn next_ticket() -> u64 {
    static NEXT: AtomicU64 = AtomicU64::new(1);
    NEXT.fetch_add(1, Ordering::Relaxed)
}

pub(crate) fn executor() -> &'static tokio::runtime::Runtime {
    static EXECUTOR: OnceLock<tokio::runtime::Runtime> = OnceLock::new();
    EXECUTOR.get_or_init(|| {
        tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .worker_threads(4)
            .build()
            .expect("script executor")
    })
}

pub(crate) fn js_error(ctx: &Ctx<'_>, error: rquickjs::Error) -> anyhow::Error {
    if error.is_exception() {
        let value = ctx.catch();
        let stack = value
            .as_object()
            .and_then(|v| v.get::<_, String>("stack").ok());
        let message = rquickjs::Coerced::<String>::from_js(ctx, value)
            .map(|v| v.0)
            .unwrap_or_else(|_| "JavaScript exception".into());
        anyhow!("{message}\n{}", stack.unwrap_or_default())
    } else {
        anyhow!(error.to_string())
    }
}

fn evaluate(ctx: &Ctx<'_>, code: &str) -> Result<String> {
    ctx.eval::<String, _>(code).map_err(|e| js_error(ctx, e))
}

impl Engine {
    pub fn open(options: Options) -> Result<Self> {
        let (events, event_receiver) = tokio::sync::mpsc::channel(256);
        Self::open_with_events(options, events, event_receiver)
    }
    fn open_with_events(
        options: Options,
        events: tokio::sync::mpsc::Sender<String>,
        event_receiver: tokio::sync::mpsc::Receiver<String>,
    ) -> Result<Self> {
        let saved_options = options.clone();
        let event_sender = events.clone();
        let (stopped_sender, stopped) = tokio::sync::watch::channel(false);
        let (commands, incoming) = mpsc::channel();
        let closed = Arc::new(AtomicBool::new(false));
        let stop = closed.clone();
        let sender = commands.clone();
        let (ready, initialized) = mpsc::sync_channel(1);
        std::thread::Builder::new()
            .name("venera-quickjs".into())
            .spawn(move || {
                let result = (|| -> Result<()> {
                    let runtime = Runtime::new()?;
                    runtime.set_max_stack_size(2 * 1024 * 1024);
                    let deadline = Arc::new(Mutex::new(Instant::now() + Duration::from_secs(30)));
                    let interrupt = deadline.clone();
                    let interrupt_stop = stop.clone();
                    runtime.set_interrupt_handler(Some(Box::new(move || {
                        interrupt_stop.load(Ordering::Relaxed)
                            || Instant::now() > *interrupt.lock().unwrap_or_else(|v| v.into_inner())
                    })));
                    let context = Context::full(&runtime)?;
                    let host = Rc::new(RefCell::new(Host::new(options, sender, events)?));
                    context.with(|ctx| -> Result<()> {
                        let callback = host.clone();
                        let function =
                            Function::new(ctx.clone(), move |message: String| -> String {
                                let response = (|| -> Result<Value> {
                                    let data = unpack(&serde_json::from_str(&message)?)?;
                                    callback.borrow_mut().handle(&data)
                                })();
                                match response {
                                    Ok(response) => response.to_string(),
                                    Err(e) => json!({"error":format!("{e:#}")}).to_string(),
                                }
                            })
                            .map_err(|e| js_error(&ctx, e))?;
                        ctx.globals()
                            .set("__nativeHost", function)
                            .map_err(|e| js_error(&ctx, e))?;
                        ctx.globals()
                            .set("appVersion", host.borrow().options.version.clone())
                            .map_err(|e| js_error(&ctx, e))?;
                        ctx.eval::<(), _>(include_str!("script_bridge.js"))
                            .map_err(|e| js_error(&ctx, e))?;
                        ctx.eval::<(), _>(include_str!("../../assets/init.js"))
                            .map_err(|e| js_error(&ctx, e))?;
                        ctx.eval::<(), _>(include_str!("source_bridge.js"))
                            .map_err(|e| js_error(&ctx, e))?;
                        ctx.eval::<(), _>(include_str!("image_bridge.js"))
                            .map_err(|e| js_error(&ctx, e))?;
                        Ok(())
                    })?;
                    let _ = ready.send(Ok(()));
                    while !stop.load(Ordering::Relaxed) {
                        *deadline.lock().unwrap_or_else(|v| v.into_inner()) =
                            Instant::now() + Duration::from_secs(30);
                        match incoming.recv_timeout(Duration::from_millis(10)) {
                            Ok(Command::Eval(code, reply)) => {
                                let result = context.with(|ctx| evaluate(&ctx, &code));
                                let _ = reply.send(result);
                            }
                            Ok(Command::CancelImage(id)) => context.with(|ctx| {
                                let _ =
                                    ctx.eval::<(), _>(format!("__images.cancel({})", json!(id)));
                            }),
                            Ok(Command::PrepareSource(code, reply)) => {
                                let previous = host.borrow().options.validation;
                                host.borrow_mut().options.validation = true;
                                let result = context.with(|ctx| evaluate(&ctx, &code));
                                host.borrow_mut().options.validation = previous;
                                let _ = reply.send(result);
                            }
                            Ok(Command::Configure(options, reply)) => {
                                host.borrow_mut().options = *options;
                                let _ = reply.send(Ok("null".into()));
                            }
                            Ok(Command::Settle(id, result)) => {
                                let (value, error) = match result {
                                    Ok(value) => (pack(&value), Value::Null),
                                    Err(e) => (json!(["null"]), json!(format!("{e:#}"))),
                                };
                                context.with(|ctx| {
                                    let _ = ctx.eval::<(), _>(format!(
                                        "__venera.settle({id},{value},{error})"
                                    ));
                                });
                            }
                            Ok(Command::Wake) | Err(mpsc::RecvTimeoutError::Timeout) => {}
                            Err(mpsc::RecvTimeoutError::Disconnected) => break,
                        }
                        for _ in 0..1024 {
                            if stop.load(Ordering::Relaxed) {
                                break;
                            }
                            // rquickjs 0.9's Runtime API wraps a borrowed error
                            // context as owned. Run jobs through our existing
                            // context so an interrupted async job cannot release
                            // it a second time during error cleanup.
                            let executed = context.with(|ctx| {
                                let executed = ctx.execute_pending_job();
                                if executed {
                                    let _ = ctx.catch();
                                }
                                executed
                            });
                            if !executed {
                                break;
                            }
                        }
                    }
                    runtime.set_interrupt_handler(None);
                    Ok(())
                })();
                if let Err(e) = result {
                    let _ = ready.send(Err(e));
                }
                stop.store(true, Ordering::Relaxed);
                stopped_sender.send_replace(true);
            })?;
        initialized
            .recv()
            .context("Script worker exited during initialization")??;
        Ok(Self {
            local_root: std::sync::RwLock::new(None),
            commands,
            closed,
            events: tokio::sync::Mutex::new(event_receiver),
            event_sender,
            options: Mutex::new(saved_options),
            stopped,
            source_locks: Mutex::new(HashMap::new()),
            source_management: Mutex::new(None),
        })
    }
    pub fn options(&self) -> Result<Options> {
        Ok(self
            .options
            .lock()
            .map_err(|_| anyhow!("Script options poisoned"))?
            .clone())
    }
    pub fn prepare_source(&self, code: String) -> Result<String> {
        ensure!(
            !self.closed.load(Ordering::Relaxed),
            "JavaScript runtime is closed"
        );
        let (reply, receive) = mpsc::sync_channel(1);
        self.commands
            .send(Command::PrepareSource(code, reply))
            .context("Script worker stopped")?;
        receive.recv().context("Script worker stopped")?
    }
    pub fn source_lock(&self, key: &str) -> Arc<tokio::sync::RwLock<()>> {
        self.source_locks
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .entry(key.into())
            .or_default()
            .clone()
    }
    pub fn cancel_image(&self, id: &str) {
        // A synchronous Flutter cancellation must also return while a source
        // callback is still running on this worker's QuickJS thread.
        let _ = self.commands.send(Command::CancelImage(id.to_owned()));
    }
    /// A cancellable source worker has its own JS heap and host requests. Account,
    /// settings and cookies still use the same persistent stores. Platform events
    /// are delivered through the application's existing event listener.
    pub fn fork_sources(&self) -> Result<Self> {
        let codes = unpack(&serde_json::from_str(
            &self.evaluate("__sources.snapshot()")?,
        )?)?;
        let (_, receiver) = tokio::sync::mpsc::channel(1);
        let engine = Self::open_with_events(
            self.options
                .lock()
                .map_err(|_| anyhow!("Script options poisoned"))?
                .clone(),
            self.event_sender.clone(),
            receiver,
        )?;
        for code in codes.as_array().context("Invalid source snapshot")? {
            engine.evaluate(&format!("__sources.install({})", code))?;
        }
        Ok(engine)
    }
    pub async fn shutdown(&self) {
        self.close();
        let mut stopped = self.stopped.clone();
        if !*stopped.borrow_and_update() {
            let _ = stopped.changed().await;
        }
    }
    pub async fn next_event(&self) -> Option<String> {
        let mut stopped = self.stopped.clone();
        if *stopped.borrow_and_update() {
            return None;
        }
        let mut events = self.events.lock().await;
        tokio::select! {
            event = events.recv() => event,
            _ = stopped.changed() => None,
        }
    }
    pub fn query(&self, code: String) -> Result<String> {
        ensure!(
            !self.closed.load(Ordering::Relaxed),
            "JavaScript runtime is closed"
        );
        let (reply, receive) = mpsc::sync_channel(1);
        self.commands
            .send(Command::Eval(code, reply))
            .context("Script worker stopped")?;
        receive.recv().context("Script worker stopped")?
    }
    pub fn configure(&self, options: Options) -> Result<()> {
        *self
            .options
            .lock()
            .map_err(|_| anyhow!("Script options poisoned"))? = options.clone();
        let (reply, receive) = mpsc::sync_channel(1);
        self.commands
            .send(Command::Configure(Box::new(options), reply))
            .context("Script worker stopped")?;
        receive.recv().context("Script worker stopped")??;
        Ok(())
    }
    pub fn evaluate(&self, source: &str) -> Result<String> {
        self.query(format!(
            "__venera.evaluate({})",
            serde_json::to_string(source)?
        ))
    }
    pub fn settle(&self, id: u64, value: Value, error: Option<String>) -> Result<()> {
        if let Some(reply) = native_platform_replies()
            .lock()
            .map_err(|_| anyhow!("Platform replies poisoned"))?
            .remove(&id)
        {
            let _ = reply.send(error.map_or(Ok(value), |error| Err(anyhow!(error))));
            return Ok(());
        }
        let target = platform_replies()
            .lock()
            .map_err(|_| anyhow!("Platform replies poisoned"))?
            .remove(&id);
        target
            .as_ref()
            .unwrap_or(&self.commands)
            .send(Command::Settle(
                id,
                error.map_or(Ok(value), |e| Err(anyhow!(e))),
            ))
            .context("Script worker stopped")
    }
    pub(crate) async fn request_platform(&self, data: Value) -> Result<Value> {
        ensure!(
            !self.closed.load(Ordering::Relaxed),
            "JavaScript runtime is closed"
        );
        struct Pending(u64);
        impl Drop for Pending {
            fn drop(&mut self) {
                native_platform_replies()
                    .lock()
                    .unwrap_or_else(|error| error.into_inner())
                    .remove(&self.0);
            }
        }
        let ticket = next_ticket();
        let (sender, receiver) = tokio::sync::oneshot::channel();
        native_platform_replies()
            .lock()
            .map_err(|_| anyhow!("Platform replies poisoned"))?
            .insert(ticket, sender);
        let _pending = Pending(ticket);
        let work = async {
            self.event_sender
                .send(
                    json!({"event":"platform","ticket":ticket,"data":pack(&data),"reply":true})
                        .to_string(),
                )
                .await
                .context("Platform event receiver closed")?;
            receiver.await.context("Platform reply cancelled")?
        };
        let mut stopped = self.stopped.clone();
        let shutdown = async {
            let already_stopped = *stopped.borrow_and_update();
            if !already_stopped {
                let _ = stopped.changed().await;
            }
        };
        tokio::select! {
            _ = shutdown => Err(anyhow!("JavaScript runtime is closed")),
            result = work => result,
        }
    }
    pub async fn promise(&self, id: u64) -> Result<String> {
        struct Pending<'a>(&'a Engine, u64);
        impl Drop for Pending<'_> {
            fn drop(&mut self) {
                let _ = self
                    .0
                    .query(format!("(__venera.discardPromise({}),'null')", self.1));
            }
        }
        let _pending = Pending(self, id);
        loop {
            let result: Value =
                serde_json::from_str(&self.query(format!("__venera.promise({id})"))?)?;
            if let Some(error) = result.get("error") {
                return Err(anyhow!(error
                    .as_str()
                    .unwrap_or("JavaScript rejection")
                    .to_owned()));
            }
            if let Some(value) = result.get("value") {
                return Ok(value.to_string());
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    }
    pub fn close(&self) {
        self.closed.store(true, Ordering::Relaxed);
        let _ = self.commands.send(Command::Wake);
    }
}
impl Drop for Engine {
    fn drop(&mut self) {
        self.close();
    }
}

pub fn unpack(wire: &Value) -> Result<Value> {
    let kind = wire[0].as_str().context("Invalid bridge value")?;
    Ok(match kind {
        "null" => Value::Null,
        "string" | "bool" | "number" => wire[1].clone(),
        "bigint" => wire[1].clone(),
        "bytes" => json!({"$bytes":wire[1]}),
        "function" => json!({"$function":wire[1]}),
        "array" => Value::Array(
            wire[1]
                .as_array()
                .context("Invalid array")?
                .iter()
                .map(unpack)
                .collect::<Result<_>>()?,
        ),
        "object" => Value::Object(
            wire[1]
                .as_array()
                .context("Invalid object")?
                .iter()
                .map(|entry| {
                    Ok((
                        entry[0].as_str().context("Invalid key")?.to_owned(),
                        unpack(&entry[1])?,
                    ))
                })
                .collect::<Result<_>>()?,
        ),
        _ => return Err(anyhow!("Unsupported bridge value {kind}")),
    })
}
pub fn pack(value: &Value) -> Value {
    match value {
        Value::Null => json!(["null"]),
        Value::Bool(v) => json!(["bool", v]),
        Value::Number(v) => json!(["number", v]),
        Value::String(v) => json!(["string", v]),
        Value::Array(v) => json!(["array", v.iter().map(pack).collect::<Vec<_>>()]),
        Value::Object(v) if v.len() == 1 && v.contains_key("$bytes") => {
            json!(["bytes", v["$bytes"]])
        }
        Value::Object(v) if v.len() == 1 && v.contains_key("$function") => {
            json!(["function", v["$function"]])
        }
        Value::Object(v) => json!([
            "object",
            v.iter()
                .map(|(k, v)| json!([k, pack(v)]))
                .collect::<Vec<_>>()
        ]),
    }
}

struct Host {
    options: Options,
    documents: crate::script_html::Documents,
    commands: mpsc::Sender<Command>,
    events: tokio::sync::mpsc::Sender<String>,
    platform_tickets: Vec<u64>,
    tasks: Vec<tokio::task::JoinHandle<()>>,
}
impl Drop for Host {
    fn drop(&mut self) {
        for task in &self.tasks {
            task.abort();
        }
        if let Ok(mut replies) = platform_replies().lock() {
            for id in &self.platform_tickets {
                replies.remove(id);
            }
        }
    }
}
impl Host {
    fn new(
        options: Options,
        commands: mpsc::Sender<Command>,
        events: tokio::sync::mpsc::Sender<String>,
    ) -> Result<Self> {
        std::fs::create_dir_all(PathBuf::from(&options.data_path).join("comic_source"))?;
        Ok(Self {
            options,
            documents: Default::default(),
            commands,
            events,
            platform_tickets: vec![],
            tasks: vec![],
        })
    }
    fn asynchronous(
        &mut self,
        future: impl std::future::Future<Output = Result<Value>> + Send + 'static,
    ) -> Value {
        let ticket = next_ticket();
        let commands = self.commands.clone();
        self.tasks.retain(|task| !task.is_finished());
        self.tasks.push(executor().spawn(async move {
            let result = future.await;
            let _ = commands.send(Command::Settle(ticket, result));
        }));
        json!({"ticket":ticket})
    }
    fn handle(&mut self, data: &Value) -> Result<Value> {
        let method = data["method"]
            .as_str()
            .context("Missing script host method")?;
        if self.options.validation {
            ensure!(
                [
                    "html",
                    "convert",
                    "random",
                    "uuid",
                    "getLocale",
                    "getPlatform",
                    "load_data",
                    "load_setting",
                    "isLogged",
                    "log"
                ]
                .contains(&method)
                    || (method == "cookie" && data["function"] == "get"),
                "Side effects are unavailable during source validation"
            );
        }
        let value = match method {
            "modify_image" => {
                let bytes = crate::script_crypto::bytes(&data["data"])?;
                let script = text(data, "script")?.to_owned();
                return Ok(self.asynchronous(async move {
                    Ok(crate::script_crypto::binary(
                        crate::api::media::modify_image(bytes, script).await?,
                    ))
                }));
            }
            "html" => self.documents.handle(data)?,
            "convert" => crate::script_crypto::convert(data)?,
            "random" => {
                use rand::Rng;
                let min = data["min"].as_f64().unwrap_or(0.);
                let max = data["max"].as_f64().unwrap_or(1.);
                let value = min + (max - min) * rand::thread_rng().gen::<f64>();
                if data["type"] == "double" {
                    json!(value)
                } else {
                    json!(value as i64)
                }
            }
            "uuid" => uuid::Uuid::now_v1(&rand::random::<[u8; 6]>())
                .to_string()
                .into(),
            "getLocale" => self.options.locale.clone().into(),
            "getPlatform" => self.options.platform.clone().into(),
            "load_data" => source_data(&self.options.data_path, text(data, "key")?)?
                [text(data, "data_key")?]
            .clone(),
            "load_setting" => {
                let data_key = text(data, "setting_key")?;
                let loaded = source_data(&self.options.data_path, text(data, "key")?)?;
                crate::source_settings::effective(
                    &data["definition"],
                    &loaded["settings"][data_key],
                )
            }
            "edit_source_setting" => {
                let key = text(data, "key")?;
                let setting = text(data, "setting_key")?;
                let definition = &data["definition"];
                crate::source_settings::ensure_editable(definition)?;
                let value = if data["reset"] == true {
                    None
                } else {
                    crate::source_settings::required_value(definition, &data["value"])?;
                    Some(data["value"].clone())
                };
                write_source_setting(&self.options.data_path, key, setting, value)?;
                let _ = self
                    .events
                    .try_send(json!({"event":"sourceChanged","key":key}).to_string());
                Value::Null
            }
            "isLogged" => (!source_data(&self.options.data_path, text(data, "key")?)?["account"]
                .is_null())
            .into(),
            "save_data" | "delete_data" => {
                let key = text(data, "key")?;
                let field = text(data, "data_key")?;
                update_source(
                    &self.options.data_path,
                    key,
                    &[field.into()],
                    if method == "delete_data" {
                        None
                    } else {
                        Some(data["data"].clone())
                    },
                )?;
                let _ = self
                    .events
                    .try_send(json!({"event":"sourceChanged","key":key}).to_string());
                Value::Null
            }
            "cookie" => cookie(&self.options, data)?,
            "delay" => {
                let delay = data["time"].as_u64().unwrap_or(0);
                return Ok(self.asynchronous(async move {
                    tokio::time::sleep(Duration::from_millis(delay)).await;
                    Ok(Value::Null)
                }));
            }
            "http" => {
                let data = data.clone();
                let options = self.options.clone();
                return Ok(self.asynchronous(async move {
                    Ok(match http(&options, &data).await {
                        Ok(v) => v,
                        Err(e) => {
                            json!({"status":null,"headers":{},"body":null,"error":format!("{e:#}")})
                        }
                    })
                }));
            }
            "compute" => {
                let source = text(data, "function")?.to_owned();
                let args = data.get("args").cloned().unwrap_or_else(|| json!([]));
                let options = self.options.clone();
                return Ok(self.asynchronous(async move { compute(options, source, args).await }));
            }
            "log" => {
                self.events
                    .try_send(json!({"event":"log","data":pack(data)}).to_string())
                    .context("Script event queue full")?;
                Value::Null
            }
            "UI" | "setClipboard" | "getClipboard" => {
                ensure!(
                    self.options.worker_depth == 0,
                    "Platform UI is unavailable inside compute workers"
                );
                let ticket = next_ticket();
                let immediate = method == "UI"
                    && matches!(
                        data["function"].as_str(),
                        Some("showMessage" | "launchUrl" | "cancelLoading" | "showLoading")
                    );
                if !immediate {
                    platform_replies()
                        .lock()
                        .map_err(|_| anyhow!("Platform replies poisoned"))?
                        .insert(ticket, self.commands.clone());
                    self.platform_tickets.push(ticket);
                }
                self.events.try_send(json!({"event":"platform","ticket":ticket,"data":pack(data),"reply":!immediate}).to_string()).context("Script event queue full")?;
                if !immediate {
                    return Ok(json!({"ticket":ticket}));
                }
                if data["function"] == "showLoading" {
                    json!(ticket)
                } else {
                    Value::Null
                }
            }
            _ => return Err(anyhow!("Unknown script host method: {method}")),
        };
        Ok(json!({"value":pack(&value)}))
    }
}
fn text<'a>(data: &'a Value, key: &str) -> Result<&'a str> {
    data[key].as_str().with_context(|| format!("Missing {key}"))
}

static DATA_WRITES: Mutex<()> = Mutex::new(());
fn source_path(directory: &str, key: &str) -> Result<PathBuf> {
    ensure!(
        !key.is_empty() && key.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'_'),
        "Invalid source key"
    );
    Ok(PathBuf::from(directory)
        .join("comic_source")
        .join(format!("{key}.data")))
}
pub fn source_data(directory: &str, key: &str) -> Result<Value> {
    let _storage = crate::backup_storage::access();
    let _guard = DATA_WRITES
        .lock()
        .map_err(|_| anyhow!("Source data lock poisoned"))?;
    read_source_data(directory, key)
}

fn read_source_data(directory: &str, key: &str) -> Result<Value> {
    let path = source_path(directory, key)?;
    match std::fs::read(path) {
        Ok(bytes) => Ok(serde_json::from_slice(&bytes)?),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(json!({})),
        Err(e) => Err(e.into()),
    }
}
pub fn update_source(
    directory: &str,
    key: &str,
    path: &[String],
    value: Option<Value>,
) -> Result<()> {
    ensure!(
        path.first()
            .is_some_and(|key| !matches!(key.as_str(), "setting" | "settings")),
        "Use the source settings interface for this field"
    );
    mutate_source_data(directory, key, |data| apply_source_data(data, path, value))
}

fn write_source_setting(
    directory: &str,
    key: &str,
    setting: &str,
    value: Option<Value>,
) -> Result<()> {
    mutate_source_data(directory, key, |data| {
        let root = data.as_object_mut().context("Invalid source data")?;
        let settings = root.entry("settings").or_insert_with(|| json!({}));
        if !settings.is_object() {
            *settings = json!({});
        }
        let fields = settings.as_object_mut().unwrap();
        if let Some(value) = value {
            fields.insert(setting.to_owned(), value);
        } else {
            fields.remove(setting);
        }
        Ok(())
    })
}

fn apply_source_data(current: &mut Value, path: &[String], value: Option<Value>) -> Result<()> {
    if path.is_empty() {
        *current = value.unwrap_or_else(|| json!({}));
        return Ok(());
    }
    if let Some(array) = current.as_array_mut() {
        let index: usize = path[0].parse()?;
        ensure!(index < array.len(), "Source data array index out of range");
        if path.len() == 1 && value.is_none() {
            array.remove(index);
            return Ok(());
        }
        return apply_source_data(&mut array[index], &path[1..], value);
    }
    let object = current
        .as_object_mut()
        .context("Expected source data object")?;
    if path.len() == 1 {
        match value {
            Some(value) => {
                object.insert(path[0].clone(), value);
            }
            None => {
                object.remove(&path[0]);
            }
        }
    } else {
        apply_source_data(
            object.entry(path[0].clone()).or_insert_with(|| json!({})),
            &path[1..],
            value,
        )?;
    }
    Ok(())
}

fn mutate_source_data(
    directory: &str,
    key: &str,
    edit: impl FnOnce(&mut Value) -> Result<()>,
) -> Result<()> {
    let _storage = crate::backup_storage::access();
    let _guard = DATA_WRITES
        .lock()
        .map_err(|_| anyhow!("Source data lock poisoned"))?;
    let mut data = read_source_data(directory, key)?;
    edit(&mut data)?;
    let target = source_path(directory, key)?;
    std::fs::create_dir_all(target.parent().unwrap())?;
    let mut file = tempfile::NamedTempFile::new_in(target.parent().unwrap())?;
    serde_json::to_writer(file.as_file_mut(), &data)?;
    file.flush()?;
    file.as_file().sync_all()?;
    file.persist(target)?;
    Ok(())
}

fn cookie(options: &Options, data: &Value) -> Result<Value> {
    let store = CookieStore::open(options.cookie_path())?;
    let url = text(data, "url")?.to_owned();
    match text(data, "function")? {
        "get" => Ok(Value::Array(store.load(url)?.into_iter().map(|cookie| json!({
            "name": cookie.name, "value": cookie.value, "domain": cookie.domain,
            "path": cookie.path, "expires": cookie.expires_ms, "max-age": cookie.max_age,
            "secure": cookie.secure, "httpOnly": cookie.http_only,
            "session": cookie.expires_ms.is_none()
        })).collect())),
        "set" => {
            let cookies = data["cookies"].as_array().context("Missing cookies")?
                .iter().map(|cookie| Ok(StoredCookie {
                    name: text(cookie, "name")?.into(),
                    value: text(cookie, "value")?.into(),
                    domain: cookie["domain"].as_str().map(str::to_owned),
                    path: cookie["path"].as_str().map(str::to_owned),
                    expires_ms: cookie["expires"].as_i64(),
                    max_age: cookie["max-age"].as_i64(),
                    secure: cookie["secure"] == true,
                    http_only: cookie["httpOnly"] == true,
                })).collect::<Result<_>>()?;
            store.save(url, cookies)?;
            Ok(Value::Null)
        }
        "delete" => {
            store.delete(url, None)?;
            Ok(Value::Null)
        }
        _ => Err(anyhow!("Unknown cookie operation")),
    }
}

async fn http(options: &Options, data: &Value) -> Result<Value> {
    let mut headers: Vec<_> = data["headers"]
        .as_object()
        .into_iter()
        .flatten()
        .map(|(name, value)| HttpHeader {
            name: name.clone(),
            value: value
                .as_str()
                .map(str::to_owned)
                .unwrap_or_else(|| value.to_string()),
        })
        .collect();
    let body = &data["data"];
    let body = if let Some(text) = body.as_str() {
        Some(text.as_bytes().to_vec())
    } else if body.get("$bytes").is_some() || body.is_array() {
        Some(crate::script_crypto::bytes(body)?)
    } else if body.is_object() {
        match crate::http_policy::header(&headers, "content-type") {
            Some(value) if value.contains("application/x-www-form-urlencoded") => {
                Some(serde_urlencoded::to_string(body.as_object().unwrap())?.into_bytes())
            }
            content_type => {
                if content_type.is_none() {
                    headers.push(HttpHeader {
                        name: "content-type".into(),
                        value: "application/json".into(),
                    });
                }
                Some(serde_json::to_vec(body)?)
            }
        }
    } else {
        None
    };
    let image_request = data["_requestId"]
        .as_str()
        .map(|id| crate::image_tasks::request(id).context("Image request cancelled"))
        .transpose()?;
    let probe = options.probe || image_request.as_ref().is_some_and(|request| request.probe);
    if probe || image_request.is_some() {
        // A probe leaves both caches untouched. Reader image transfers manage
        // their own disk entries and invalidate stale HTTP responses on reload.
        headers.retain(|header| !header.name.eq_ignore_ascii_case("cache-time"));
        headers.push(HttpHeader {
            name: "cache-time".into(),
            value: if probe { "no-store" } else { "no" }.into(),
        });
    }
    let cancellation = image_request
        .as_ref()
        .map(|r| r.cancellation.clone())
        .unwrap_or_else(|| Arc::new(crate::api::http::HttpCancellation::new()));
    let cookie_path = options.cookie_path();
    let http = crate::http_policy::source_options(&cookie_path, &options.http);
    let response = crate::api::http::source_http_request(
        text(data, "url")?.into(),
        text(data, "http_method")?.into(),
        headers,
        body,
        &crate::api::http::HttpUpload::new(),
        false,
        http,
        SourceHttpOptions {
            cookie_path,
            user_agent: options.user_agent.clone(),
            legacy_clearance_user_agent: (!options.cloudflare_user_agent.is_empty())
                .then(|| options.cloudflare_user_agent.clone()),
        },
        &cancellation,
    )
    .await?;
    let status = response.status();
    let mut headers = HashMap::<String, String>::new();
    for header in response.headers() {
        headers
            .entry(header.name)
            .and_modify(|v| {
                v.push(',');
                v.push_str(&header.value);
            })
            .or_insert(header.value);
    }
    let mut bytes = Vec::new();
    let total = headers
        .get("content-length")
        .and_then(|v| v.parse::<u64>().ok());
    while let Some(chunk) = response.next_chunk(&cancellation).await? {
        bytes.extend(chunk);
        if let Some(progress) = &image_request {
            progress.progress(bytes.len() as u64, total);
        }
    }
    let chapter_links = if data["_chapterLinks"] == true && (200..300).contains(&status) {
        crate::chapter_links::from_html(&response.url(), &String::from_utf8_lossy(&bytes))
    } else {
        None
    };
    let body = if data["bytes"] == true {
        crate::script_crypto::binary(bytes)
    } else {
        String::from_utf8_lossy(&bytes).into_owned().into()
    };
    let mut result = json!({"status":status,"headers":headers,"body":body,"error":null});
    if let Some(links) = chapter_links {
        result["_chapterLinks"] = links;
    }
    Ok(result)
}

pub async fn compute(mut options: Options, source: String, args: Value) -> Result<Value> {
    static LIMIT: OnceLock<tokio::sync::Semaphore> = OnceLock::new();
    ensure!(
        options.worker_depth < 8,
        "Maximum nested compute depth exceeded"
    );
    let _permit = if options.worker_depth == 0 {
        Some(
            LIMIT
                .get_or_init(|| tokio::sync::Semaphore::new(4))
                .acquire()
                .await?,
        )
    } else {
        None
    };
    options.worker_depth += 1;
    let engine = Engine::open(options)?;
    let result: Value = serde_json::from_str(
        &engine.evaluate(&format!("({source})(...__venera.unpack({}))", pack(&args)))?,
    )?;
    if result[0] == "promise" {
        let result = engine
            .promise(result[1].as_u64().context("Invalid promise")?)
            .await?;
        unpack(&serde_json::from_str(&result)?)
    } else {
        unpack(&result)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn options(path: &str) -> Options {
        Options {
            worker_depth: 0,
            validation: false,
            probe: false,
            data_path: path.into(),
            version: "1.6.3".into(),
            locale: "zh_CN".into(),
            platform: "test".into(),
            user_agent: "Venera test".into(),
            cloudflare_user_agent: String::new(),
            http: crate::api::http::HttpOptions {
                proxy: None,
                dns_overrides: HashMap::new(),
                tls_sni: true,
                verify_certificates: true,
                connect_timeout_ms: 1000,
                receive_timeout_ms: 1000,
                max_redirects: 5,
            },
        }
    }
    #[test]
    fn runtime_binary_html_functions_and_source_storage() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let engine = Engine::open(options(temp.path().to_str().unwrap()))?;
        let eval =
            |s: &str| -> Result<Value> { unpack(&serde_json::from_str(&engine.evaluate(s)?)?) };
        assert_eq!(
            eval("Convert.decodeUtf8(Convert.encodeUtf8('漫画'))")?,
            "漫画"
        );
        assert_eq!(
            eval("Convert.encodeBase64(new Uint8Array([0,255]).buffer)")?,
            "AP8="
        );
        assert_eq!(
            eval("new HtmlDocument('<p>A<b>B</b></p>').querySelector('p').text")?,
            "AB"
        );
        assert_eq!(
            eval("new Map([['group', new Map([['1', 'Chapter 1']])]])")?,
            json!({"group": {"1": "Chapter 1"}})
        );
        let function: Value = serde_json::from_str(&engine.evaluate("x=>x+1")?)?;
        let id = function[1].as_u64().unwrap();
        assert_eq!(
            unpack(&serde_json::from_str(&engine.query(format!(
                "__venera.call({id},['array',[['number',4]]])"
            ))?)?)?,
            5
        );
        eval("sendMessage({method:'save_data',key:'test',data_key:'account',data:['a','b']})")?;
        assert_eq!(eval("sendMessage({method:'isLogged',key:'test'})")?, true);
        assert_eq!(
            source_data(temp.path().to_str().unwrap(), "test")?["account"],
            json!(["a", "b"])
        );
        assert!(eval("throw new Error('expected error')")
            .unwrap_err()
            .to_string()
            .contains("expected error"));
        assert!(eval(
            "sendMessage({method:'localFile',operation:'remove',path:'android://library'})"
        )
        .unwrap_err()
        .to_string()
        .contains("Unknown script host method"));
        engine.close();
        assert!(engine.evaluate("1").is_err());
        Ok(())
    }
    #[tokio::test]
    async fn chapter_loader_reads_navigation_from_the_existing_source_request() -> Result<()> {
        use std::io::{Read, Write};
        let server = std::net::TcpListener::bind("127.0.0.1:0")?;
        let origin = format!("http://{}", server.local_addr()?);
        let worker = std::thread::spawn(move || -> std::io::Result<()> {
            let (mut socket, _) = server.accept()?;
            let mut request = [0; 4096];
            let read = socket.read(&mut request)?;
            assert!(request[..read].starts_with(b"GET /2 "));
            let html = "<a href='/1'>上一话</a><a href='/3'>下一话</a>";
            write!(
                socket,
                "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{html}",
                html.len()
            )
        });
        let temp = tempfile::tempdir()?;
        let engine = Engine::open(options(temp.path().to_str().unwrap()))?;
        engine.evaluate(r#"ComicSource.sources.fixture = {comic: {
            images: ['page.jpg'],
            async loadEp(id, ep) {
                if (ep.startsWith('http')) {
                    const result = await Network.get(ep);
                    if (!result.body.includes('上一话') || '_chapterLinks' in result) throw Error('Invalid source response');
                }
                return {images: this.images};
            }
        }}; undefined"#)?;
        for (ep, navigation) in [
            (
                format!("{origin}/2"),
                json!({"previous":format!("{origin}/1"),"next":format!("{origin}/3")}),
            ),
            ("opaque-episode-id".into(), Value::Null),
        ] {
            let promise: Value = serde_json::from_str(&engine.evaluate(&format!(
                "__venera.loadChapter('fixture','book',{})",
                json!(ep)
            ))?)?;
            let result = engine.promise(promise[1].as_u64().unwrap()).await?;
            assert_eq!(
                unpack(&serde_json::from_str(&result)?)?,
                json!({"images":["page.jpg"], "navigation":navigation})
            );
        }
        worker.join().unwrap()?;
        Ok(())
    }

    #[tokio::test]
    async fn runtime_promises_ui_events_and_compute() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let options = options(temp.path().to_str().unwrap());
        let engine = Engine::open(options.clone())?;
        let rejected: Value =
            serde_json::from_str(&engine.evaluate("Promise.reject(new Error('HTTP 404'))")?)?;
        assert!(engine
            .promise(rejected[1].as_u64().unwrap())
            .await
            .unwrap_err()
            .to_string()
            .contains("HTTP 404"));
        let promise: Value = serde_json::from_str(
            &engine.evaluate("new Promise(resolve=>setTimeout(()=>resolve(42),5))")?,
        )?;
        assert_eq!(
            unpack(&serde_json::from_str(
                &engine.promise(promise[1].as_u64().unwrap()).await?
            )?)?,
            42
        );
        let promise: Value = serde_json::from_str(&engine.evaluate("getClipboard()")?)?;
        let event: Value = serde_json::from_str(&engine.events.lock().await.recv().await.unwrap())?;
        engine.settle(event["ticket"].as_u64().unwrap(), json!("clipboard"), None)?;
        assert_eq!(
            unpack(&serde_json::from_str(
                &engine.promise(promise[1].as_u64().unwrap()).await?
            )?)?,
            "clipboard"
        );
        assert_eq!(
            compute(options, "async (a,b)=>a+b".into(), json!([3, 4])).await?,
            7
        );
        Ok(())
    }
}
