//! Keeps a connection to the broker and delivers over it what is in the
//! [`Outbox`].
//!
//! Every connection gets a new rumqttc client. So nothing of an old one is
//! left that rumqttc could send again on its own: only the outbox decides what
//! is sent after a connection was lost.

use std::{collections::VecDeque, error::Error, sync::Arc, time::Duration};

use rumqttc::{
    Outgoing,
    v5::{
        AsyncClient, ClientError, ConnectionError, Event, EventLoop, Incoming, MqttOptions,
        StateError,
        mqttbytes::{
            Error as DecodeError, QoS,
            v5::{
                ConnAckProperties, ConnectReturnCode, DisconnectReasonCode, PubAckReason, Publish,
            },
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
    /// The broker does not support this, which delivery needs.
    Unusable(&'static str),
    /// There was one, and it was lost.
    Dropped {
        error: Box<dyn Error + Send + Sync>,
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
            Ok(Ended::Unusable(missing)) => {
                if reported.as_deref() != Some(missing) {
                    error!(missing, "MQTT broker does not support what TeslaMate needs");
                    reported = Some(missing.to_owned());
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
    let properties = match event_loop.poll().await {
        Ok(Event::Incoming(Incoming::ConnAck(answer))) => answer.properties,
        Ok(_) => None,
        Err(error) => return Ended::NotConnected(error),
    };
    if let Some(missing) = properties.as_ref().and_then(missing) {
        return Ended::Unusable(missing);
    }
    let largest_packet = properties.and_then(|properties| properties.max_packet_size);
    info!("MQTT connection has been established");
    let connected = Instant::now();

    // Both run until one of them ends. Neither is ever started again, as
    // rumqttc can lose a message when a call of `poll` is dropped.
    let (requested, requests) = unbounded_channel();
    let delivery = Delivery {
        outbox: &outbox,
        requests,
        unanswered: VecDeque::new(),
        held_back: None,
    };
    let error = tokio::select! {
        error = send(&client, &outbox, &requested, largest_packet) => error.into(),
        error = receive(&mut event_loop, delivery) => error,
    };

    Ended::Dropped {
        error,
        lasted: connected.elapsed(),
    }
}

/// What the broker lacks. If it cannot acknowledge a value, none counts as
/// delivered, and if it cannot retain one, later subscribers never learn the
/// state. It would close the connection as soon as it got the first value.
fn missing(properties: &ConnAckProperties) -> Option<&'static str> {
    if properties.max_qos == Some(0) {
        Some("QoS 1")
    } else if properties.retain_available == Some(0) {
        Some("retained messages")
    } else {
        None
    }
}

/// Hands the values over to rumqttc, and their topics to [`Delivery`].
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

/// Keeps rumqttc going until the connection ends.
async fn receive(
    event_loop: &mut EventLoop,
    mut delivery: Delivery<'_>,
) -> Box<dyn Error + Send + Sync> {
    loop {
        match event_loop.poll().await {
            Ok(event) => {
                if let Err(error) = delivery.handle(event) {
                    return error.into();
                }
            }
            Err(error) => {
                // rumqttc reads several packets at once, and returns only the
                // error if the last one ends the connection.
                for event in std::mem::take(&mut event_loop.state.events) {
                    let _ = delivery.handle(event);
                }
                if let Some(reason) = refusal(&error) {
                    delivery.refuse_oldest(&reason);
                }
                return error.into();
            }
        }
    }
}

/// Follows what rumqttc sends, and settles the values the broker answers to.
struct Delivery<'a> {
    outbox: &'a Outbox,
    /// The topics handed over to rumqttc, which sends them in this order.
    requests: UnboundedReceiver<String>,
    /// The packet ids and topics the broker did not answer to, the oldest first.
    unanswered: VecDeque<(u16, String)>,
    /// The packet id that rumqttc wants to use again, but is not answered yet.
    /// Until it is, rumqttc sends nothing.
    held_back: Option<u16>,
}

impl Delivery<'_> {
    /// Fails if rumqttc sends nothing any more over this connection.
    fn handle(&mut self, event: Event) -> Result<(), &'static str> {
        match event {
            // rumqttc names only the id of the packet it sent.
            Event::Outgoing(Outgoing::Publish(packet)) => {
                self.held_back = None;
                if let Ok(topic) = self.requests.try_recv() {
                    self.unanswered.push_back((packet, topic));
                }
            }
            Event::Outgoing(Outgoing::AwaitAck(packet)) => self.held_back = Some(packet),
            Event::Incoming(Incoming::PubAck(answer)) => {
                let sent = self
                    .unanswered
                    .iter()
                    .position(|(packet, _)| *packet == answer.pkid)
                    .and_then(|position| self.unanswered.remove(position));
                let Some((packet, topic)) = sent else {
                    return Ok(());
                };
                if accepted(answer.reason) {
                    self.outbox.settle(&topic);
                } else {
                    self.refuse(&topic, &format!("{:?}", answer.reason));
                    // rumqttc takes only an accepted value as the answer.
                    if self.held_back == Some(packet) {
                        return Err("the packet id of a refused value stays in use");
                    }
                }
            }
            _ => {}
        }
        Ok(())
    }

    /// Brokers usually answer in turn, so a refusal without a packet id means
    /// the oldest value.
    fn refuse_oldest(&mut self, reason: &str) {
        if let Some((_, topic)) = self.unanswered.pop_front() {
            self.refuse(&topic, reason);
        }
    }

    /// Sending the value again would not change the answer.
    fn refuse(&self, topic: &str, reason: &str) {
        error!(topic, %reason, "MQTT broker refuses a value");
        self.outbox.settle(topic);
    }
}

/// The reason if the connection ended because the broker refused a value.
fn refusal(error: &ConnectionError) -> Option<String> {
    let ConnectionError::MqttState(error) = error else {
        return None;
    };
    match error {
        // An acknowledgement with a reason that MQTT 5 does not provide for it.
        // mosquitto sends 0x95, packet too large, for a value that is larger
        // than its `message_size_limit`.
        StateError::Deserialization(DecodeError::InvalidConnectReturnCode(code))
            if *code >= 0x80 =>
        {
            Some(
                DisconnectReasonCode::try_from(*code)
                    .map_or_else(|_| format!("0x{code:02X}"), |reason| format!("{reason:?}")),
            )
        }
        // Values are all that is sent, so nothing else can be meant.
        StateError::ServerDisconnect {
            reason_code:
                reason @ (DisconnectReasonCode::NotAuthorized
                | DisconnectReasonCode::TopicNameInvalid
                | DisconnectReasonCode::PacketTooLarge
                | DisconnectReasonCode::PayloadFormatInvalid
                | DisconnectReasonCode::RetainNotSupported
                | DisconnectReasonCode::QoSNotSupported),
            ..
        } => Some(format!("{reason:?}")),
        _ => None,
    }
}

const fn accepted(reason: PubAckReason) -> bool {
    matches!(
        reason,
        PubAckReason::Success | PubAckReason::NoMatchingSubscribers
    )
}

fn packet_size(topic: &str, message: &Message) -> usize {
    let mut packet = Publish::new(
        topic,
        QoS::AtLeastOnce,
        message.value.as_bytes().to_vec(),
        None,
    );
    // rumqttc sets the id later. Without one, it does not count its two bytes,
    // which can also make the length field longer.
    packet.pkid = 1;
    packet.size()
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
