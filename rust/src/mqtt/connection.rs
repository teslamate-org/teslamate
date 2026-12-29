//! Keeps a connection to the broker and delivers over it what is in the
//! [`Outbox`].
//!
//! Every connection gets a new rumqttc client. So nothing of an old one is
//! left that rumqttc could send again on its own: only the outbox decides what
//! is sent after a connection was lost.

use std::{collections::HashMap, sync::Arc, time::Duration};

use rumqttc::{
    Outgoing,
    v5::{
        AsyncClient, ClientError, ConnectionError, Event, EventLoop, Incoming, MqttOptions,
        mqttbytes::{
            QoS,
            v5::{ConnectReturnCode, PubAckReason, Publish},
        },
    },
};
use tokio::{
    sync::mpsc::{UnboundedReceiver, UnboundedSender, unbounded_channel},
    time::{Instant, sleep},
};
use tracing::{error, info, warn};

use super::{
    Retain,
    outbox::{Message, Outbox},
};

/// How many values rumqttc takes over before it sends them. As few as
/// possible, because a newer value can only replace one in the outbox.
const REQUESTS: usize = 1;

/// How long to wait before the next connection.
pub struct Backoff {
    shortest: Duration,
    longest: Duration,
    next: Duration,
}

impl Backoff {
    pub const fn new(shortest: Duration, longest: Duration) -> Self {
        Self {
            shortest,
            longest,
            next: shortest,
        }
    }

    /// The time to wait, which doubles from one call to the next.
    fn wait(&mut self) -> Duration {
        let wait = self.next;
        self.next = (wait * 2).min(self.longest);
        wait
    }

    /// Starts over, unless the connection was too short to prove that the
    /// broker keeps it. Otherwise a broker that drops every connection at once
    /// would be asked for a new one every second.
    fn connection_lasted(&mut self, duration: Duration) {
        if duration >= self.longest {
            self.next = self.shortest;
        }
    }
}

/// Why there is no connection any more.
pub enum Ended {
    /// The broker cannot be reached or refuses the connection.
    NotConnected(ConnectionError),
    /// There was one, and it was lost.
    Dropped {
        error: Box<dyn std::error::Error + Send + Sync>,
        lasted: Duration,
    },
}

/// Connects again and again, for as long as the runtime runs. Whatever ends a
/// connection, a bug in it included, ends neither the program nor the attempts:
/// the logging of the car has to go on without MQTT.
pub async fn keep<C>(connect: impl Fn() -> C + Send, outbox: Arc<Outbox>, mut backoff: Backoff)
where
    C: Future<Output = Ended> + Send + 'static,
{
    let mut reported = None;
    loop {
        // A task of its own, so that a panic ends only this connection.
        let ended = tokio::spawn(connect()).await;
        outbox.connection_lost();

        match ended {
            Ok(Ended::Dropped { error, lasted }) => {
                warn!(%error, "MQTT connection has been dropped");
                reported = None;
                backoff.connection_lasted(lasted);
            }
            Ok(Ended::NotConnected(error)) => {
                // Once, not at every attempt.
                let reason = error.to_string();
                if reported.as_ref() != Some(&reason) {
                    report(&error);
                    reported = Some(reason);
                }
            }
            Err(error) => error!(%error, "MQTT client crashed"),
        }

        sleep(backoff.wait()).await;
    }
}

fn report(error: &ConnectionError) {
    match error {
        ConnectionError::ConnectionRefused(
            reason @ (ConnectReturnCode::ServerUnavailable
            | ConnectReturnCode::ServerBusy
            | ConnectReturnCode::ConnectionRateExceeded),
        ) => warn!(?reason, "MQTT broker refuses the connection for now"),
        ConnectionError::ConnectionRefused(reason) => {
            error!(?reason, "MQTT broker refuses the connection");
        }
        // The broker was reached. One without MQTT 5 answers in a format that
        // rumqttc does not read.
        ConnectionError::MqttState(error) => {
            warn!(%error, "MQTT connection failed; the broker has to support MQTT 5");
        }
        error => warn!(%error, "MQTT connection failed"),
    }
}

/// Connects and delivers the values in the outbox until the connection ends.
pub async fn connect(options: MqttOptions, outbox: Arc<Outbox>) -> Ended {
    let (client, mut event_loop) = AsyncClient::new(options, REQUESTS);

    // The answer of the broker is the first event. Nothing else is awaited
    // meanwhile: the connection is made within this call, and dropping the call
    // would abort it.
    let largest_packet = match event_loop.poll().await {
        Ok(Event::Incoming(Incoming::ConnAck(answer))) => answer
            .properties
            .and_then(|properties| properties.max_packet_size),
        Ok(_) => None,
        Err(error) => return Ended::NotConnected(error),
    };
    info!("MQTT connection has been established");
    let connected = Instant::now();

    // Both run until one of them ends. Neither is ever started again, as
    // rumqttc can lose a message when a call of `poll` is dropped.
    let (requested, requests) = unbounded_channel();
    let error = tokio::select! {
        error = send(&client, &outbox, &requested, largest_packet) => error.into(),
        error = receive(&mut event_loop, &outbox, requests) => error.into(),
    };

    Ended::Dropped {
        error,
        lasted: connected.elapsed(),
    }
}

/// Hands the values over to rumqttc, and their topics to [`receive`].
async fn send(
    client: &AsyncClient,
    outbox: &Outbox,
    requested: &UnboundedSender<String>,
    largest_packet: Option<u32>,
) -> ClientError {
    loop {
        let (topic, message) = outbox.next().await;

        // The broker would end the connection, again and again.
        if largest_packet.is_some_and(|largest| packet_size(&topic, &message) > largest as usize) {
            error!(topic, "MQTT value is larger than the broker accepts");
            outbox.settle(&topic);
            continue;
        }

        // First the topic, as the event of the packet can come at once. It has
        // a receiver for as long as this function runs.
        let _ = requested.send(topic.clone());
        let retain = message.retain == Retain::Retain;
        if let Err(error) = client
            .publish(topic, QoS::AtLeastOnce, retain, message.value)
            .await
        {
            return error;
        }
    }
}

/// Keeps rumqttc going and settles the values the broker answers to.
async fn receive(
    event_loop: &mut EventLoop,
    outbox: &Outbox,
    mut requests: UnboundedReceiver<String>,
) -> ConnectionError {
    let mut topics = HashMap::new();
    loop {
        match event_loop.poll().await {
            // rumqttc names only the id of the packet it sent. It sends the
            // values in the order in which they were handed over.
            Ok(Event::Outgoing(Outgoing::Publish(packet))) => {
                if let Ok(topic) = requests.try_recv() {
                    topics.insert(packet, topic);
                }
            }
            Ok(Event::Incoming(Incoming::PubAck(answer))) => {
                if let Some(topic) = topics.remove(&answer.pkid) {
                    if !accepted(answer.reason) {
                        error!(topic, reason = ?answer.reason, "MQTT broker refuses a value");
                    }
                    outbox.settle(&topic);
                }
            }
            Ok(_) => {}
            Err(error) => return error,
        }
    }
}

const fn accepted(reason: PubAckReason) -> bool {
    matches!(
        reason,
        PubAckReason::Success | PubAckReason::NoMatchingSubscribers
    )
}

/// The size with the packet id, which rumqttc adds later.
fn packet_size(topic: &str, message: &Message) -> usize {
    const PACKET_ID: usize = 2;
    let packet = Publish::new(
        topic,
        QoS::AtLeastOnce,
        message.value.as_bytes().to_vec(),
        None,
    );
    packet.size() + PACKET_ID
}

#[cfg(test)]
mod tests {
    use super::{Backoff, Duration};

    const SECOND: Duration = Duration::from_secs(1);

    #[test]
    fn doubles_the_time_between_two_attempts_up_to_the_longest() {
        let mut backoff = Backoff::new(SECOND, 5 * SECOND);
        let waits: Vec<Duration> = (0..5).map(|_| backoff.wait()).collect();
        assert_eq!(waits, [1, 2, 4, 5, 5].map(|seconds| seconds * SECOND));
    }

    #[test]
    fn starts_over_only_after_a_connection_that_lasted() {
        let mut backoff = Backoff::new(SECOND, 5 * SECOND);
        backoff.wait();
        backoff.connection_lasted(4 * SECOND);
        assert_eq!(backoff.wait(), 2 * SECOND);
        backoff.connection_lasted(5 * SECOND);
        assert_eq!(backoff.wait(), SECOND);
    }
}
