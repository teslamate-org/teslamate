//! The delivery as the broker sees it: every test runs against a broker that
//! listens on this machine, decodes every packet and answers only what the
//! test tells it to.

use std::{
    error::Error,
    io,
    sync::{
        Arc, Mutex, PoisonError,
        atomic::{AtomicBool, Ordering},
    },
    time::Duration,
};

use bytes::BytesMut;
use rumqttc::v5::{
    MqttOptions,
    mqttbytes::{
        Error as DecodeError, QoS,
        v5::{
            ConnAck, ConnAckProperties, ConnectReturnCode, Packet, PubAck, PubAckReason, Publish,
        },
    },
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
    time::{sleep, timeout},
};
use tracing::subscriber::DefaultGuard;
use tracing_subscriber::fmt::MakeWriter;

use super::{
    Publisher, Retain,
    connection::{self, Backoff},
    outbox::Outbox,
};

type Result<T> = std::result::Result<T, Box<dyn Error>>;

/// How long a test waits for something that has to happen.
const LIMIT: Duration = Duration::from_secs(5);

/// How long a test waits to see that something does not happen.
const SILENCE: Duration = Duration::from_millis(150);

struct Broker(TcpListener);

impl Broker {
    async fn start() -> Result<Self> {
        Ok(Self(TcpListener::bind(("127.0.0.1", 0)).await?))
    }

    /// A publisher that connects to this broker, and again 10 ms after a
    /// connection ended.
    fn publisher(&self) -> Result<Publisher> {
        let options = MqttOptions::new("test", "127.0.0.1", self.0.local_addr()?.port());
        let outbox = Arc::new(Outbox::default());
        let connect = {
            let outbox = Arc::clone(&outbox);
            move || connection::connect(options.clone(), Arc::clone(&outbox))
        };
        tokio::spawn(connection::keep(connect, Arc::clone(&outbox), backoff()));
        Ok(Publisher { outbox })
    }

    /// The next client, whose request to connect is not answered yet.
    async fn client(&self) -> Result<Client> {
        let (stream, _) = timeout(LIMIT, self.0.accept()).await??;
        let mut client = Client {
            stream,
            received: BytesMut::new(),
        };
        match client.packet().await? {
            Packet::Connect(..) => Ok(client),
            packet => Err(format!("not a request to connect: {packet:?}").into()),
        }
    }

    /// The next client, connected.
    async fn connected(&self) -> Result<Client> {
        let mut client = self.client().await?;
        client.answer(ConnectReturnCode::Success, None).await?;
        Ok(client)
    }
}

const fn backoff() -> Backoff {
    Backoff::new(Duration::from_millis(10), Duration::from_millis(10))
}

struct Client {
    stream: TcpStream,
    received: BytesMut,
}

impl Client {
    async fn packet(&mut self) -> Result<Packet> {
        timeout(LIMIT, async {
            loop {
                match Packet::read(&mut self.received, None) {
                    Ok(packet) => return Ok(packet),
                    Err(DecodeError::InsufficientBytes(_)) => {}
                    Err(error) => return Err(error.into()),
                }
                if self.stream.read_buf(&mut self.received).await? == 0 {
                    return Err("the client closed the connection".into());
                }
            }
        })
        .await?
    }

    async fn send(&mut self, packet: Packet) -> Result<()> {
        let mut bytes = BytesMut::new();
        packet.write(&mut bytes, None)?;
        Ok(self.stream.write_all(&bytes).await?)
    }

    /// Answers the request to connect.
    async fn answer(
        &mut self,
        code: ConnectReturnCode,
        properties: Option<ConnAckProperties>,
    ) -> Result<()> {
        self.send(Packet::ConnAck(ConnAck {
            session_present: false,
            code,
            properties,
        }))
        .await
    }

    async fn value(&mut self) -> Result<Publish> {
        match self.packet().await? {
            Packet::Publish(publish) => Ok(publish),
            packet => Err(format!("not a value: {packet:?}").into()),
        }
    }

    /// The next value as `topic=value`, which the broker acknowledges.
    async fn acknowledged(&mut self) -> Result<String> {
        let value = self.value().await?;
        self.acknowledge(&value, PubAckReason::Success).await?;
        text(&value)
    }

    async fn acknowledge(&mut self, value: &Publish, reason: PubAckReason) -> Result<()> {
        let mut answer = PubAck::new(value.pkid, None);
        answer.reason = reason;
        self.send(Packet::PubAck(answer)).await
    }

    /// Whether the client sends nothing for a while.
    async fn is_silent(&mut self) -> bool {
        timeout(SILENCE, self.packet()).await.is_err()
    }
}

fn text(value: &Publish) -> Result<String> {
    let topic = std::str::from_utf8(&value.topic)?;
    let payload = std::str::from_utf8(&value.payload)?;
    Ok(format!("{topic}={payload}"))
}

/// What is logged while this lives. The tests run on one thread, on which all
/// tasks run, too.
#[derive(Clone, Default)]
struct Logs(Arc<Mutex<Vec<u8>>>);

impl Logs {
    fn capture() -> (Self, DefaultGuard) {
        let logs = Self::default();
        let subscriber = tracing_subscriber::fmt()
            .with_writer(logs.clone())
            .with_ansi(false)
            .with_target(false)
            .without_time()
            .finish();
        (logs, tracing::subscriber::set_default(subscriber))
    }

    fn lines(&self) -> Vec<String> {
        let logs = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        String::from_utf8_lossy(&logs)
            .lines()
            .map(|line| line.trim_start().to_owned())
            .collect()
    }
}

impl io::Write for Logs {
    fn write(&mut self, line: &[u8]) -> io::Result<usize> {
        self.0
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .extend_from_slice(line);
        Ok(line.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

impl MakeWriter<'_> for Logs {
    type Writer = Self;

    fn make_writer(&self) -> Self {
        self.clone()
    }
}

#[tokio::test]
async fn delivers_a_value_until_the_broker_acknowledges_it() -> Result<()> {
    let broker = Broker::start().await?;
    let publisher = broker.publisher()?;
    let mut client = broker.connected().await?;

    publisher.publish("state", "online", Retain::Retain);
    let value = client.value().await?;
    assert_eq!(text(&value)?, "state=online");
    assert_eq!((value.qos, value.retain), (QoS::AtLeastOnce, true));
    drop(client);

    let mut client = broker.connected().await?;
    assert_eq!(client.acknowledged().await?, "state=online");
    // Sent only once the acknowledgement has arrived.
    publisher.publish("state", "", Retain::NoRetain);
    let value = client.value().await?;
    assert_eq!(text(&value)?, "state=");
    assert_eq!((value.qos, value.retain), (QoS::AtLeastOnce, false));
    drop(client);

    let mut client = broker.connected().await?;
    assert_eq!(client.acknowledged().await?, "state=");
    assert!(client.is_silent().await);
    Ok(())
}

#[tokio::test]
async fn delivers_everything_published_while_the_broker_was_away() -> Result<()> {
    let broker = Broker::start().await?;
    let publisher = broker.publisher()?;
    let topics = 300;
    for topic in 0..topics {
        publisher.publish(format!("t/{topic}"), "old", Retain::Retain);
        publisher.publish(format!("t/{topic}"), "new", Retain::Retain);
    }

    let mut client = broker.connected().await?;
    for topic in 0..topics {
        assert_eq!(client.acknowledged().await?, format!("t/{topic}=new"));
    }
    assert!(client.is_silent().await);
    Ok(())
}

#[tokio::test]
async fn delivers_a_burst_over_an_open_connection() -> Result<()> {
    let broker = Broker::start().await?;
    let publisher = broker.publisher()?;
    let mut client = broker.connected().await?;
    assert!(client.is_silent().await);

    let topics = 300;
    for topic in 0..topics {
        publisher.publish(format!("t/{topic}"), "1", Retain::Retain);
    }
    for topic in 0..topics {
        assert_eq!(client.acknowledged().await?, format!("t/{topic}=1"));
    }
    Ok(())
}

#[tokio::test]
async fn sends_a_newer_value_only_after_the_answer_to_the_last_one() -> Result<()> {
    let broker = Broker::start().await?;
    let publisher = broker.publisher()?;
    let mut client = broker.connected().await?;

    publisher.publish("speed", "1", Retain::Retain);
    let first = client.value().await?;
    assert_eq!(text(&first)?, "speed=1");
    publisher.publish("speed", "2", Retain::Retain);
    publisher.publish("speed", "3", Retain::Retain);
    publisher.publish("power", "1", Retain::Retain);
    assert_eq!(client.acknowledged().await?, "power=1");
    assert!(client.is_silent().await);

    client.acknowledge(&first, PubAckReason::Success).await?;
    assert_eq!(client.acknowledged().await?, "speed=3");
    Ok(())
}

#[tokio::test]
async fn sends_only_the_newer_value_over_the_next_connection() -> Result<()> {
    let broker = Broker::start().await?;
    let publisher = broker.publisher()?;
    let mut client = broker.connected().await?;

    publisher.publish("speed", "1", Retain::Retain);
    assert_eq!(text(&client.value().await?)?, "speed=1");
    publisher.publish("speed", "2", Retain::Retain);
    drop(client);

    let mut client = broker.connected().await?;
    assert_eq!(client.acknowledged().await?, "speed=2");
    assert!(client.is_silent().await);
    Ok(())
}

#[tokio::test]
async fn values_do_not_interrupt_the_attempt_to_connect() -> Result<()> {
    let broker = Broker::start().await?;
    let publisher = broker.publisher()?;
    let mut client = broker.client().await?;

    // A broker that takes its time, while the car reports its speed.
    for speed in 0..40 {
        publisher.publish("speed", speed.to_string(), Retain::Retain);
        sleep(Duration::from_millis(5)).await;
    }

    client.answer(ConnectReturnCode::Success, None).await?;
    assert_eq!(client.acknowledged().await?, "speed=39");
    Ok(())
}

#[tokio::test]
async fn an_invalid_topic_does_not_keep_other_values_from_being_published() -> Result<()> {
    let (logs, _guard) = Logs::capture();
    let broker = Broker::start().await?;
    let publisher = broker.publisher()?;
    let mut client = broker.connected().await?;

    for topic in ["a/#", "a/+", "a\0", "", &"a".repeat(65_536)] {
        publisher.publish(topic, "secret", Retain::Retain);
    }
    publisher.publish("a", "1", Retain::Retain);
    assert_eq!(client.acknowledged().await?, "a=1");
    assert!(client.is_silent().await);

    let refused = logs
        .lines()
        .iter()
        .filter(|line| line.starts_with("ERROR not a valid MQTT topic"))
        .count();
    assert_eq!(refused, 5);
    Ok(())
}

#[tokio::test]
async fn drops_a_value_the_broker_refuses_and_logs_its_topic_only() -> Result<()> {
    let (logs, _guard) = Logs::capture();
    let broker = Broker::start().await?;
    let publisher = broker.publisher()?;
    let mut client = broker.connected().await?;

    publisher.publish("location", "52.5,13.4", Retain::Retain);
    let value = client.value().await?;
    client
        .acknowledge(&value, PubAckReason::NotAuthorized)
        .await?;
    assert!(client.is_silent().await);
    drop(client);

    let mut client = broker.connected().await?;
    assert!(client.is_silent().await);
    publisher.publish("location", "52.6,13.5", Retain::Retain);
    assert_eq!(client.acknowledged().await?, "location=52.6,13.5");

    let error = "ERROR MQTT broker refuses a value topic=\"location\" reason=NotAuthorized";
    assert!(logs.lines().iter().any(|line| line == error));
    assert!(!logs.lines().join("\n").contains("52.5"));
    Ok(())
}

#[tokio::test]
async fn drops_a_value_larger_than_the_broker_accepts() -> Result<()> {
    let (logs, _guard) = Logs::capture();
    let broker = Broker::start().await?;
    let publisher = broker.publisher()?;
    let mut client = broker.client().await?;
    // Besides the topic and the value, 7 bytes: 2 for the type and the length,
    // 2 for the length of the topic, 2 for the packet id, 1 for no properties.
    let (topic, largest) = ("t", 100);
    let fits = "x".repeat(largest as usize - topic.len() - 7);
    let properties = ConnAckProperties {
        max_packet_size: Some(largest),
        ..no_properties()
    };
    client
        .answer(ConnectReturnCode::Success, Some(properties))
        .await?;

    publisher.publish(topic, format!("{fits}x"), Retain::Retain);
    assert!(client.is_silent().await);
    publisher.publish(topic, fits.clone(), Retain::Retain);
    assert_eq!(client.acknowledged().await?, format!("{topic}={fits}"));

    let error = "ERROR MQTT value is larger than the broker accepts topic=\"t\"";
    assert!(logs.lines().iter().any(|line| line == error));
    Ok(())
}

const fn no_properties() -> ConnAckProperties {
    ConnAckProperties {
        session_expiry_interval: None,
        receive_max: None,
        max_qos: None,
        retain_available: None,
        max_packet_size: None,
        assigned_client_identifier: None,
        topic_alias_max: None,
        reason_string: None,
        user_properties: Vec::new(),
        wildcard_subscription_available: None,
        subscription_identifiers_available: None,
        shared_subscription_available: None,
        server_keep_alive: None,
        response_information: None,
        server_reference: None,
        authentication_method: None,
        authentication_data: None,
    }
}

#[tokio::test]
async fn keeps_trying_when_the_broker_refuses_the_connection() -> Result<()> {
    let (logs, _guard) = Logs::capture();
    let broker = Broker::start().await?;
    let publisher = broker.publisher()?;
    publisher.publish("state", "online", Retain::Retain);

    for code in [
        ConnectReturnCode::ServerBusy,
        ConnectReturnCode::NotAuthorized,
        ConnectReturnCode::NotAuthorized,
        ConnectReturnCode::NotAuthorized,
    ] {
        broker.client().await?.answer(code, None).await?;
    }
    let mut client = broker.connected().await?;
    assert_eq!(client.acknowledged().await?, "state=online");

    assert_eq!(
        logs.lines(),
        [
            "WARN MQTT broker refuses the connection for now reason=ServerBusy",
            "ERROR MQTT broker refuses the connection reason=NotAuthorized",
            "INFO MQTT connection has been established",
        ]
    );
    Ok(())
}

#[tokio::test]
async fn says_that_the_broker_has_to_support_mqtt_5() -> Result<()> {
    let (logs, _guard) = Logs::capture();
    let broker = Broker::start().await?;
    let publisher = broker.publisher()?;
    publisher.publish("state", "online", Retain::Retain);

    // MQTT 3.1.1, section 3.2: a CONNACK with the return code 1, unacceptable
    // protocol version, before the broker closes the connection.
    let mut old = broker.client().await?;
    old.stream.write_all(&[0x20, 2, 0, 1]).await?;
    drop(old);

    let mut client = broker.connected().await?;
    assert_eq!(client.acknowledged().await?, "state=online");
    let warning = "WARN MQTT connection failed; the broker has to support MQTT 5";
    assert!(
        logs.lines()
            .first()
            .is_some_and(|line| line.starts_with(warning))
    );
    Ok(())
}

/// The words of the Elixir app, see
/// `elixir/test/fixtures/contracts/mqtt_connection.json`.
#[tokio::test]
async fn logs_when_the_connection_is_made_and_lost() -> Result<()> {
    let (logs, _guard) = Logs::capture();
    let broker = Broker::start().await?;
    let _publisher = broker.publisher()?;
    drop(broker.connected().await?);
    let mut client = broker.connected().await?;
    assert!(client.is_silent().await);

    let lines = logs.lines();
    assert_eq!(lines.len(), 3, "{lines:?}");
    assert_eq!(lines[0], "INFO MQTT connection has been established");
    assert!(lines[1].starts_with("WARN MQTT connection has been dropped error="));
    assert_eq!(lines[2], "INFO MQTT connection has been established");
    Ok(())
}

#[tokio::test]
async fn a_crash_ends_neither_the_program_nor_the_delivery() -> Result<()> {
    let (logs, _guard) = Logs::capture();
    let broker = Broker::start().await?;
    let options = MqttOptions::new("test", "127.0.0.1", broker.0.local_addr()?.port());
    let outbox = Arc::new(Outbox::default());
    let publisher = Publisher {
        outbox: Arc::clone(&outbox),
    };
    publisher.publish("state", "online", Retain::Retain);

    // The first connection crashes while the value is in flight.
    let crashed = Arc::new(AtomicBool::new(false));
    let connect = {
        let outbox = Arc::clone(&outbox);
        move || {
            let (options, outbox) = (options.clone(), Arc::clone(&outbox));
            let crashed = Arc::clone(&crashed);
            async move {
                if !crashed.swap(true, Ordering::Relaxed) {
                    let (topic, _) = outbox.next().await;
                    assert_eq!(topic, "a bug");
                }
                connection::connect(options, outbox).await
            }
        }
    };
    tokio::spawn(connection::keep(connect, outbox, backoff()));

    let mut client = broker.connected().await?;
    assert_eq!(client.acknowledged().await?, "state=online");
    assert!(
        logs.lines()
            .first()
            .is_some_and(|line| line.starts_with("ERROR MQTT client crashed error="))
    );
    Ok(())
}
