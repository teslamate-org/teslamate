//! The MQTT layer: the only module that talks to the broker. It only
//! publishes and subscribes to nothing.
//!
//! It is also the only module that uses an MQTT library, rumqttc, and of that
//! only the format of the packets. The connection is our own: that of rumqttc
//! decides itself which address it uses, what it sends again and when it waits,
//! which are the very rules below. No public item here names a type of rumqttc,
//! so replacing it changes this module and nothing that calls it.
//!
//! [`Publisher::publish`] puts a value into the outbox and returns. A task of
//! its own keeps the connection and delivers what is in the outbox, so nothing
//! that logs the car ever waits for the broker. The rules:
//!
//! - Every topic holds a state, so a newer value replaces one that waits. Only
//!   a value that is not retained does not replace a retained one, as the broker
//!   would go on to retain an even older one.
//! - At most one value of a topic is on its way. A newer one waits until the
//!   broker answers or the connection ends.
//! - A value is delivered once the broker acknowledges it. What it did not
//!   acknowledge is sent again over the next connection.
//! - The topic that waited longest for an answer may be why the connection
//!   ended. Until the broker answers to it, it is sent only if there is nothing
//!   else to send.
//! - A value the broker refuses is dropped and logged. If it refuses it by
//!   closing the connection and the reason can also mean something else, that
//!   has to happen twice in a row.
//! - A broker that cannot acknowledge or retain values is not used, only logged.
//! - Messages from the broker are ignored. It can subscribe a client itself.

mod answer;
mod connection;
mod network;
mod options;
mod outbox;
mod session;
#[cfg(test)]
mod tests;

use std::{sync::Arc, time::Duration};

use tracing::error;

use self::{
    connection::Backoff,
    outbox::{Message, Outbox},
};
use crate::config::Mqtt as Config;

/// Whether the broker keeps a value for clients that subscribe later.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Retain {
    Retain,
    NoRetain,
}

/// Why the MQTT client could not be started.
#[derive(Debug, thiserror::Error)]
pub enum Error {
    /// The TLS settings are unusable. The cause is the TLS library's error,
    /// boxed so that this type does not name it.
    #[error("invalid TLS settings: {0}")]
    Tls(#[source] Box<dyn std::error::Error + Send + Sync>),
    /// The request to connect cannot be written with these settings.
    #[error("invalid MQTT settings: {0}")]
    Request(#[source] Box<dyn std::error::Error + Send + Sync>),
}

/// Publishes values, from [`start`].
#[derive(Clone)]
pub struct Publisher {
    outbox: Arc<Outbox>,
}

impl Publisher {
    /// Publishes the value of a topic, now or as soon as the broker can be
    /// reached. Never waits. An empty value removes the retained one.
    ///
    /// A topic that MQTT does not allow is logged and otherwise ignored.
    pub fn publish(&self, topic: impl Into<String>, value: impl Into<String>, retain: Retain) {
        let topic = topic.into();
        if !is_valid(&topic) {
            error!(topic, "not a valid MQTT topic");
            return;
        }
        let value = value.into();
        self.outbox.put(topic, Message { value, retain });
    }
}

/// Connects to the broker in the background, for as long as the Tokio runtime
/// runs in which this is called. Returns at once, whether or not the broker
/// can be reached.
///
/// # Errors
///
/// Fails if the configuration is unusable.
pub fn start(config: Config) -> Result<Publisher, Error> {
    let options = options::from_config(config)?;
    let outbox = Arc::new(Outbox::default());

    let connect = {
        let outbox = Arc::clone(&outbox);
        move || connection::connect(options.clone(), Arc::clone(&outbox))
    };
    let backoff = Backoff::new(Duration::from_secs(1), Duration::from_secs(30));
    tokio::spawn(connection::keep(connect, Arc::clone(&outbox), backoff));

    Ok(Publisher { outbox })
}

/// A topic that is published to: neither empty nor too long for its length
/// field, and without wildcards, which only a subscription may have.
///
/// A broker may close the connection for control characters and for those that
/// Unicode never assigns (MQTT 5, section 1.5.4), and mosquitto does.
fn is_valid(topic: &str) -> bool {
    let is_forbidden = |character: char| {
        matches!(character, '+' | '#' | '\u{FDD0}'..='\u{FDEF}')
            || character.is_control()
            || u32::from(character) & 0xFFFE == 0xFFFE
    };
    !topic.is_empty() && u16::try_from(topic.len()).is_ok() && !topic.contains(is_forbidden)
}
