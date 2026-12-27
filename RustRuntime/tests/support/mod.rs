//! A loopback stand-in for a Convex deployment's sync endpoint.
//!
//! It speaks just enough of the wire protocol for a test to see each mutation and action the
//! client sends, in order, and to decide when each is answered or the connection drops. It keeps
//! no query results: every transition is empty.

use std::{collections::HashMap, time::Duration};

use futures::{SinkExt, StreamExt};
use serde_json::{json, Value as JsonValue};
use tokio::{
    net::{TcpListener, TcpStream},
    sync::mpsc,
    time::timeout,
};
use tokio_tungstenite::{accept_async, tungstenite::Message, WebSocketStream};

pub const PROMPTLY: Duration = Duration::from_secs(5);

pub fn arguments(pairs: &[(&str, &str)]) -> HashMap<String, String> {
    pairs
        .iter()
        .map(|(name, value)| ((*name).to_owned(), (*value).to_owned()))
        .collect()
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RequestKind {
    Mutation,
    Action,
}

/// A mutation or action as the client sent it.
#[derive(Clone, Debug)]
pub struct Request {
    pub kind: RequestKind,
    pub request_id: u64,
    pub arguments: JsonValue,
}

impl Request {
    /// The string argument `name`.
    pub fn argument(&self, name: &str) -> String {
        self.arguments[0][name]
            .as_str()
            .unwrap_or_else(|| panic!("argument {name:?} in {}", self.arguments))
            .to_owned()
    }
}

pub struct FakeDeployment {
    pub url: String,
    connections: mpsc::UnboundedReceiver<FakeConnection>,
}

impl FakeDeployment {
    pub async fn start() -> Self {
        let listener = TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind a loopback port");
        let url = format!("http://{}", listener.local_addr().expect("local address"));
        let (sender, connections) = mpsc::unbounded_channel();
        tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                let sender = sender.clone();
                tokio::spawn(async move {
                    if let Some(connection) = FakeConnection::accept(stream).await {
                        let _ = sender.send(connection);
                    }
                });
            }
        });
        Self { url, connections }
    }

    /// Waits for the client's next connection to finish its handshake.
    pub async fn next_connection(&mut self) -> FakeConnection {
        timeout(PROMPTLY, self.connections.recv())
            .await
            .expect("the client connects")
            .expect("the listener is running")
    }
}

/// One client connection. Dropping it closes the socket without a close handshake.
pub struct FakeConnection {
    pub session_id: String,
    socket: WebSocketStream<TcpStream>,
    query_set: u64,
    ts: u64,
}

impl FakeConnection {
    async fn accept(stream: TcpStream) -> Option<Self> {
        let mut socket = accept_async(stream).await.ok()?;
        let connect = read_message(&mut socket).await?;
        assert_eq!(connect["type"], "Connect", "first message: {connect}");
        let session_id = connect["sessionId"].as_str()?.to_owned();
        Some(Self {
            session_id,
            socket,
            query_set: 0,
            ts: 0,
        })
    }

    /// Returns the next mutation or action, answering query-set changes along the way.
    pub async fn next_request(&mut self) -> Request {
        loop {
            let message = timeout(PROMPTLY, read_message(&mut self.socket))
                .await
                .expect("the client sends a request")
                .expect("the connection stays open");
            let kind = match message["type"].as_str() {
                Some("Mutation") => RequestKind::Mutation,
                Some("Action") => RequestKind::Action,
                Some("ModifyQuerySet") => {
                    let new_version = message["newVersion"].as_u64().expect("newVersion");
                    let start = self.version();
                    self.query_set = new_version;
                    self.transition(start).await;
                    continue;
                }
                _ => continue,
            };
            return Request {
                kind,
                request_id: message["requestId"].as_u64().expect("requestId"),
                arguments: message["args"].clone(),
            };
        }
    }

    /// Answers `request` successfully with the Convex-encoded `value`.
    pub async fn answer(&mut self, request: &Request, value: JsonValue) {
        match request.kind {
            RequestKind::Action => {
                self.send(json!({
                    "type": "ActionResponse",
                    "requestId": request.request_id,
                    "success": true,
                    "result": value,
                    "logLines": [],
                }))
                .await;
            }
            RequestKind::Mutation => {
                // A mutation completes once a transition reaches its commit timestamp.
                let start = self.version();
                self.ts += 1;
                self.send(json!({
                    "type": "MutationResponse",
                    "requestId": request.request_id,
                    "success": true,
                    "result": value,
                    "ts": encode_timestamp(self.ts),
                    "logLines": [],
                }))
                .await;
                self.transition(start).await;
            }
        }
    }

    fn version(&self) -> JsonValue {
        json!({ "querySet": self.query_set, "identity": 0, "ts": encode_timestamp(self.ts) })
    }

    async fn transition(&mut self, start: JsonValue) {
        let end = self.version();
        self.send(json!({
            "type": "Transition",
            "startVersion": start,
            "endVersion": end,
            "modifications": [],
        }))
        .await;
    }

    async fn send(&mut self, message: JsonValue) {
        self.socket
            .send(Message::Text(message.to_string().into()))
            .await
            .expect("send to the client");
    }
}

async fn read_message(socket: &mut WebSocketStream<TcpStream>) -> Option<JsonValue> {
    while let Some(frame) = socket.next().await {
        if let Message::Text(text) = frame.ok()? {
            return serde_json::from_str(&text).ok();
        }
    }
    None
}

/// Encodes a timestamp as the protocol does: base64 of its little-endian bytes.
fn encode_timestamp(ts: u64) -> String {
    base64::encode(ts.to_le_bytes())
}
