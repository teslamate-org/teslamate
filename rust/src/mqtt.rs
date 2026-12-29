//! The MQTT layer: the only module that talks to the broker and uses the
//! MQTT client, rumqttc. It only publishes and subscribes to nothing.

use rumqttc::Transport;
use rumqttc::tokio_rustls::rustls::{ClientConfig, RootCertStore, crypto::ring};
use rumqttc::v5::mqttbytes::QoS;
use rumqttc::v5::{AsyncClient, Event, Incoming, MqttOptions};
use serde::Serialize;
use std::collections::HashMap;
use std::convert::Infallible;
use std::fmt;
use std::sync::Arc;
use tokio::select;
use tokio::sync::mpsc;
use tokio::time::Duration;
use tracing::{error, info};

use crate::config::Mqtt as Config;

const NUMBER_OF_STARTUP_MESSAGES: usize = 100;
const NUMBER_OF_STARTUP_SUBSCRIPTIONS: usize = 100;

/// The retain flag for a MQTT message.
#[derive(Debug, Clone, Copy)]
pub enum Retain {
    /// The message should be retained.
    Retain,

    /// The message should not be retained.
    NoRetain,
}

pub struct MqttMessage {
    /// MQTT topic to send the message to.
    pub topic: String,

    /// MQTT message to send.
    pub payload: Vec<u8>,

    /// Should the broker retain this message?
    pub retain: Retain,

    /// What is the `QoS` of this message?
    pub qos: QoS,
}

impl MqttMessage {
    /// Create a new message.
    #[must_use]
    pub fn new(
        topic: impl Into<String>,
        payload: impl Into<String>,
        retain: Retain,
        qos: QoS,
    ) -> Self {
        Self {
            topic: topic.into(),
            payload: payload.into().bytes().collect(),
            retain,
            qos,
        }
    }

    /// Create a new message from a Mqtt Serializer
    ///
    /// # Errors
    ///
    /// If the payload cannot be serialized.
    #[cfg(test)]
    pub fn from_serializer<T: MqttSerializer>(
        topic: impl Into<String>,
        payload: &T,
        retain: Retain,
        qos: QoS,
    ) -> Result<Self, T::Error> {
        payload.serialize(topic, retain, qos)
    }
}

impl std::fmt::Debug for MqttMessage {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let payload = String::from_utf8(self.payload.clone())
            .unwrap_or_else(|_| format!("{:?}", self.payload));

        f.debug_struct("MqttMessage")
            .field("topic", &self.topic)
            .field("payload", &payload)
            .field("retain", &self.retain)
            .field("qos", &self.qos)
            .finish()
    }
}

/// A JSON MQTT message.
pub struct Json<T>(pub T);

/// The error type for JSON conversion
#[derive(Debug, thiserror::Error)]
pub enum JsonError {
    /// The payload was not a valid JSON string.
    #[error("Invalid JSON: {0}")]
    InvalidJson(#[from] serde_json::Error),
}

/// Serialize an object to a MQTT message.
pub trait MqttSerializer {
    /// The error type for serialization.
    type Error: std::error::Error;

    /// Serialize an object to a MQTT message.
    ///
    /// # Errors
    ///
    /// If the object cannot be serialized.
    fn serialize(
        &self,
        topic: impl Into<String>,
        retain: Retain,
        qos: QoS,
    ) -> Result<MqttMessage, Self::Error>;
}

impl<T: Serialize> MqttSerializer for Json<T> {
    type Error = JsonError;

    fn serialize(
        &self,
        topic: impl Into<String>,
        retain: Retain,
        qos: QoS,
    ) -> Result<MqttMessage, Self::Error> {
        let payload = serde_json::to_string(&self.0)?;
        Ok(MqttMessage::new(topic, payload, retain, qos))
    }
}

impl MqttSerializer for String {
    type Error = Infallible;
    fn serialize(
        &self,
        topic: impl Into<Self>,
        retain: Retain,
        qos: QoS,
    ) -> Result<MqttMessage, Self::Error> {
        Ok(MqttMessage::new(topic, self, retain, qos))
    }
}

#[derive(Debug)]
enum MqttCommand {
    MqttOut(MqttMessage),
}

/// Struct used to send outgoing MQTT messages.
#[derive(Clone)]
pub struct MqttTx(mpsc::Sender<MqttCommand>);

impl MqttTx {
    /// Send a message to the MQTT broker.
    pub fn try_send(&self, msg: MqttMessage) {
        let _ = self
            .0
            .try_send(MqttCommand::MqttOut(msg))
            .map_err(|e| error!("MQTT send error: {}", e));
    }

    /// Serialize and send a message to the MQTT broker.
    pub fn try_serialize_send<T: MqttSerializer>(
        &self,
        topic: impl Into<String>,
        payload: &T,
        retain: Retain,
        qos: QoS,
    ) {
        let msg = payload.serialize(topic, retain, qos);

        match msg {
            Ok(msg) => self.try_send(msg),
            Err(err) => error!("Failed to serialize message: {:?}", err),
        }
    }
}

/// Client struct used to connect to MQTT.
pub struct MqttRx {
    rx: mpsc::Receiver<MqttCommand>,
}

/// Buffers outgoing messages while the MQTT broker is unreachable, keeping
/// only the latest message per topic.
struct OfflineBuffer {
    messages: HashMap<String, MqttMessage>,
}

impl OfflineBuffer {
    fn new() -> Self {
        Self {
            messages: HashMap::new(),
        }
    }

    /// Buffer a message, replacing any message previously buffered for the
    /// same topic.
    fn push(&mut self, msg: MqttMessage) {
        self.messages.insert(msg.topic.clone(), msg);
    }

    /// Try to publish all buffered messages, removing only the ones that
    /// were published successfully. Failed messages stay buffered so they
    /// are retried on the next flush.
    fn flush(&mut self, client: &AsyncClient) {
        self.messages.retain(|topic, msg| {
            let retain = matches!(msg.retain, Retain::Retain);
            match client.try_publish(topic.clone(), msg.qos, retain, msg.payload.clone()) {
                Ok(()) => false,
                Err(err) => {
                    error!("Failed to publish buffered message: {:?}.", err);
                    true
                }
            }
        });
    }
}

impl Default for OfflineBuffer {
    fn default() -> Self {
        Self::new()
    }
}

/// Create a new MQTT client.
#[must_use]
pub fn mqtt_channel() -> (MqttTx, MqttRx) {
    // Outgoing MQTT queue.
    let (tx, rx) = mpsc::channel(NUMBER_OF_STARTUP_MESSAGES);
    (MqttTx(tx), MqttRx { rx })
}

/// Why the MQTT client could not be started.
#[derive(Debug, thiserror::Error)]
pub enum Error {
    /// The TLS settings are unusable. The cause is the TLS library's error,
    /// boxed so that this type does not name it.
    #[error("invalid TLS settings: {0}")]
    Tls(#[source] Box<dyn std::error::Error + Send + Sync>),
}

/// Connect to the MQTT broker and send messages.
///
/// # Errors
///
/// Returns an error if there is a problem with the configuration.
pub fn run_client(channel: MqttRx, config: Config) -> Result<(), Error> {
    let hostname = gethostname::gethostname();
    let hostname = hostname.to_str().unwrap_or("unknown");
    let client_id = format!("teslamate-{hostname}");

    let mut mqtt_options = MqttOptions::new(client_id, config.host, config.port);
    mqtt_options.set_keep_alive(Duration::from_secs(30));

    if config.tls {
        mqtt_options.set_transport(Transport::tls_with_config(tls_config()?.into()));
    }

    if config.tls_accept_invalid_certs {
        // insert magic here.
    }

    if let (Some(username), Some(password)) = (config.username, config.password) {
        mqtt_options.set_credentials(username, password);
    }
    mqtt_options.set_max_packet_size(Some(100 * 10 * 1024));

    let (client, mut event_loop) = AsyncClient::new(mqtt_options, NUMBER_OF_STARTUP_SUBSCRIPTIONS);

    tokio::spawn(async move {
        let mut rx = channel.rx;
        let mut offline_buffer = OfflineBuffer::new();
        let mut is_connected = false;
        let mut backoff_deadline: Option<tokio::time::Instant> = None;

        loop {
            let now = tokio::time::Instant::now();
            let can_poll = backoff_deadline.is_none_or(|d| now >= d);

            select! {
                event = event_loop.poll(), if can_poll => {
                    match event {
                        Ok(Event::Incoming(Incoming::ConnAck(_))) => {
                            info!("MQTT connected, flushing offline buffer");
                            is_connected = true;
                            backoff_deadline = None;
                            offline_buffer.flush(&client);
                        },
                        Ok(_) => {},
                        Err(err) => {
                            error!("MQTT Error: {:?}", err);
                            is_connected = false;
                            backoff_deadline = Some(now + Duration::from_secs(10));
                        }
                    }
                },
                () = tokio::time::sleep_until(backoff_deadline.unwrap_or(now + Duration::from_secs(10))), if backoff_deadline.is_some() => {
                    backoff_deadline = None;
                },
                Some(msg) = rx.recv() => {
                    match msg {
                        MqttCommand::MqttOut(msg) => {
                            let retain = matches!(msg.retain, Retain::Retain);

                            if is_connected {
                                if let Err(err) = client.try_publish(
                                    msg.topic.clone(),
                                    msg.qos,
                                    retain,
                                    msg.payload.clone(),
                                ) {
                                    error!("Failed to publish message: {:?}.", err);
                                    is_connected = false;
                                    offline_buffer.push(msg);
                                }
                            } else {
                                offline_buffer.push(msg);
                            }
                        },
                    }
                }
                else => { break; }
            };
        }
    });

    Ok(())
}

/// The crypto provider is named here, as a library cannot rely on the binary
/// to install one for the whole process: without it, rustls panics as soon as
/// a dependency compiles in a second provider.
fn tls_config() -> Result<ClientConfig, Error> {
    let config = ClientConfig::builder_with_provider(Arc::new(ring::default_provider()))
        .with_safe_default_protocol_versions()
        .map_err(|error| Error::Tls(Box::new(error)))?
        .with_root_certificates(get_root_store())
        .with_no_client_auth();
    Ok(config)
}

fn get_root_store() -> RootCertStore {
    let mut root_store = RootCertStore::empty();

    let result = rustls_native_certs::load_native_certs();
    if !result.errors.is_empty() {
        error!("Failed to load native certs: {:?}", result.errors);
        return root_store;
    }

    // Add all certificates to the root store.
    for cert in result.certs {
        _ = root_store.add(cert).map_err(|err| {
            error!("Failed to add certificate: {:?}", err);
        });
    }

    root_store
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]
    use rumqttc::tokio_rustls::rustls::crypto::CryptoProvider;
    use serde_json::json;

    use super::*;

    #[test]
    fn test_string_to_message() {
        let msg = MqttMessage::from_serializer(
            "test",
            &"test".to_string(),
            Retain::NoRetain,
            QoS::AtLeastOnce,
        )
        .unwrap();
        assert_eq!(msg.topic, "test");
        assert_eq!(msg.payload, b"test");
        assert_eq!(msg.qos, QoS::AtLeastOnce);
        assert!(matches!(msg.retain, Retain::NoRetain));
    }

    #[test]
    fn test_json_to_message() {
        let msg = MqttMessage::from_serializer(
            "test",
            &Json(json!({
                "code": 200,
                "success": true,
                "payload": {
                    "features": [
                        "serde",
                        "json"
                    ],
                    "homepage": null
                }
            })),
            Retain::NoRetain,
            QoS::AtLeastOnce,
        )
        .unwrap();
        println!("{msg:?}");
        assert_eq!(msg.topic, "test");
        assert_eq!(msg.payload, b"{\"code\":200,\"payload\":{\"features\":[\"serde\",\"json\"],\"homepage\":null},\"success\":true}");
        assert_eq!(msg.qos, QoS::AtLeastOnce);
        assert!(matches!(msg.retain, Retain::NoRetain));
    }

    fn offline_buffer_with_messages() -> OfflineBuffer {
        let mut buffer = OfflineBuffer::new();
        buffer.push(MqttMessage::new(
            "teslamate/car/1/latitude",
            "1",
            Retain::Retain,
            QoS::AtLeastOnce,
        ));
        buffer.push(MqttMessage::new(
            "teslamate/car/1/longitude",
            "2",
            Retain::Retain,
            QoS::AtLeastOnce,
        ));
        buffer
    }

    #[test]
    fn test_offline_buffer_keeps_latest_message_per_topic() {
        let mut buffer = offline_buffer_with_messages();

        // A newer message on the same topic replaces the buffered one.
        buffer.push(MqttMessage::new(
            "teslamate/car/1/latitude",
            "3",
            Retain::Retain,
            QoS::AtLeastOnce,
        ));

        assert_eq!(buffer.messages.len(), 2);

        let mut payloads: HashMap<_, _> = buffer
            .messages
            .into_iter()
            .map(|(topic, msg)| (topic, String::from_utf8(msg.payload).unwrap()))
            .collect();
        assert_eq!(payloads.remove("teslamate/car/1/latitude").unwrap(), "3");
        assert_eq!(payloads.remove("teslamate/car/1/longitude").unwrap(), "2");
    }

    #[test]
    fn test_offline_buffer_flush_removes_published_messages() {
        let options = MqttOptions::new("test", "localhost", 1883);
        let (client, _event_loop) = AsyncClient::new(options, 10);

        let mut buffer = offline_buffer_with_messages();
        buffer.flush(&client);

        assert!(buffer.messages.is_empty());
    }

    #[test]
    fn test_offline_buffer_flush_keeps_failed_messages() {
        let options = MqttOptions::new("test", "localhost", 1883);
        let (client, event_loop) = AsyncClient::new(options, 10);
        drop(event_loop); // Closes the request channel: publishes will fail.

        let mut buffer = offline_buffer_with_messages();
        buffer.flush(&client);

        assert_eq!(buffer.messages.len(), 2);
    }

    #[test]
    fn test_tls_config_needs_no_process_wide_crypto_provider() {
        assert!(CryptoProvider::get_default().is_none());
        assert!(tls_config().is_ok());
    }
}
